// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {UpgradeableBeacon} from "openzeppelin-contracts/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {Wallet} from "../src/Wallet.sol";
import {WalletProxy} from "../src/WalletProxy.sol";

contract TransferReceiver {
    address public payer;

    receive() external payable {
        payer = msg.sender;
    }
}

interface DelegationWallet {
    function grantNativeTransfer(address session, address recipient, uint256 cap, uint48 expiry)
        external
        returns (bytes32);
    function revokeNativeTransfer(bytes32 id) external;
    function revokeAllNativeTransfers() external;
    function redeemDelegations(bytes[] calldata contexts, bytes32[] calldata modes, bytes[] calldata executions)
        external;
}

contract ReenteringSession {
    DelegationWallet immutable manager;
    bytes32 id;
    bool public nestedSucceeded;

    constructor(DelegationWallet manager_) {
        manager = manager_;
    }

    function redeem(bytes32 grantId) external {
        id = grantId;
        _callManager();
    }

    function _redeem() external {
        _callManager();
    }

    function _callManager() private {
        bytes[] memory contexts = new bytes[](1);
        contexts[0] = abi.encode(id);
        bytes[] memory executions = new bytes[](1);
        executions[0] = abi.encodePacked(address(this), uint256(1));
        manager.redeemDelegations(contexts, new bytes32[](1), executions);
    }

    receive() external payable {
        try this._redeem() {
            nestedSucceeded = true;
        } catch {}
    }
}

contract NativeDelegationTest is Test {
    Wallet wallet;
    DelegationWallet manager;
    address session = makeAddr("session");
    address recipient = makeAddr("recipient");

    function setUp() public {
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(new Wallet()), address(this));
        wallet = Wallet(payable(address(new WalletProxy(address(beacon), new bytes(32)))));
        manager = DelegationWallet(address(wallet));
        vm.deal(address(wallet), 1 ether);
    }

    function test_sessionRedeemsTwoTransfersFromWallet() public {
        bytes32 id = grant(100);
        redeem(id, session, recipient, 40);
        redeem(id, session, recipient, 60);
        assertEq(recipient.balance, 100);
        assertEq(address(wallet).balance, 1 ether - 100);
    }

    function test_transferRunsFromGrantingAccount() public {
        recipient = address(new TransferReceiver());
        redeem(grant(100), session, recipient, 40);
        assertEq(TransferReceiver(payable(recipient)).payer(), address(wallet));
    }

    function test_recipientCannotReenterEvenWhenItIsTheSession() public {
        ReenteringSession receiver = new ReenteringSession(manager);
        session = address(receiver);
        recipient = session;
        receiver.redeem(grant(2));
        assertEq(recipient.balance, 1);
        assertFalse(receiver.nestedSucceeded());
    }

    function test_onlyAccountCanIssueOrRevoke() public {
        vm.prank(session);
        vm.expectRevert();
        manager.grantNativeTransfer(session, recipient, 100, uint48(block.timestamp + 60));
        bytes32 id = grant(100);
        vm.prank(session);
        vm.expectRevert();
        manager.revokeNativeTransfer(id);
        vm.prank(session);
        vm.expectRevert();
        manager.revokeAllNativeTransfers();
        redeem(id, session, recipient, 100);
    }

    function test_revokeAndEpochInvalidateOldContexts() public {
        bytes32 revoked = grant(100);
        bytes32 previousEpoch = grant(100);
        vm.prank(address(wallet));
        manager.revokeNativeTransfer(revoked);
        vm.expectRevert();
        redeem(revoked, session, recipient, 1);
        vm.prank(address(wallet));
        manager.revokeAllNativeTransfers();
        vm.expectRevert();
        redeem(previousEpoch, session, recipient, 1);
        redeem(grant(100), session, recipient, 1);
    }

    function test_contextCannotRedeemAgainstAnotherManager() public {
        bytes32 id = grant(100);
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(new Wallet()), address(this));
        DelegationWallet other = DelegationWallet(address(new WalletProxy(address(beacon), new bytes(32))));
        (bytes[] memory contexts, bytes32[] memory modes, bytes[] memory executions) = one(id, recipient, 40);
        vm.prank(session);
        vm.expectRevert();
        other.redeemDelegations(contexts, modes, executions);
        assertEq(recipient.balance, 0);
    }

    function test_exactExpiryAndChainMismatchFail() public {
        bytes32 id = grant(100);
        uint256 original = block.chainid;
        vm.chainId(original + 1);
        vm.expectRevert();
        redeem(id, session, recipient, 1);
        vm.chainId(original);
        vm.warp(block.timestamp + 60);
        vm.expectRevert();
        redeem(id, session, recipient, 1);
    }

    function test_mismatchedArraysAndUnsupportedModesFail() public {
        (bytes[] memory contexts, bytes32[] memory modes, bytes[] memory executions) = one(grant(100), recipient, 40);
        vm.prank(session);
        vm.expectRevert();
        manager.redeemDelegations(contexts, new bytes32[](0), executions);
        modes[0] = bytes32(uint256(1) << 240); // try/allow-failure mode
        vm.prank(session);
        vm.expectRevert();
        manager.redeemDelegations(contexts, modes, executions);
        modes[0] = bytes32(0);
        executions[0] = bytes.concat(executions[0], hex"abcdef01");
        vm.prank(session);
        vm.expectRevert();
        manager.redeemDelegations(contexts, modes, executions);
        assertEq(recipient.balance, 0);
    }

    function test_batchRevertsAllEffectsOnBudgetFailure() public {
        bytes32 id = grant(100);
        (bytes[] memory contexts, bytes32[] memory modes, bytes[] memory executions) = one(id, recipient, 40);
        modes[0] = bytes32(uint256(1) << 248);
        NativeCall[] memory calls = new NativeCall[](2);
        calls[0] = NativeCall(recipient, 60, "");
        calls[1] = NativeCall(recipient, 41, "");
        executions[0] = abi.encode(calls);
        vm.prank(session);
        vm.expectRevert();
        manager.redeemDelegations(contexts, modes, executions);
        assertEq(recipient.balance, 0);
        calls[1].value = 40;
        executions[0] = abi.encode(calls);
        vm.prank(session);
        manager.redeemDelegations(contexts, modes, executions);
        assertEq(recipient.balance, 100);
    }

    struct NativeCall {
        address target;
        uint256 value;
        bytes data;
    }

    function grant(uint256 cap) internal returns (bytes32) {
        // The independent Anvil fixture exercises a genuinely signed owner UserOp.
        vm.prank(address(wallet));
        return manager.grantNativeTransfer(session, recipient, cap, uint48(block.timestamp + 60));
    }

    function redeem(bytes32 id, address caller, address target, uint256 value) internal {
        (bytes[] memory contexts, bytes32[] memory modes, bytes[] memory executions) = one(id, target, value);
        vm.prank(caller);
        manager.redeemDelegations(contexts, modes, executions);
    }

    function one(bytes32 id, address target, uint256 value)
        internal
        pure
        returns (bytes[] memory contexts, bytes32[] memory modes, bytes[] memory executions)
    {
        contexts = new bytes[](1);
        contexts[0] = abi.encode(id);
        modes = new bytes32[](1);
        executions = new bytes[](1);
        executions[0] = abi.encodePacked(target, value);
    }
}
