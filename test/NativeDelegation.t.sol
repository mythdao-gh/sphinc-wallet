// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {UpgradeableBeacon} from "openzeppelin-contracts/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {Wallet} from "../src/Wallet.sol";
import {WalletProxy} from "../src/WalletProxy.sol";

interface DelegationWallet {
    function grantNativeTransfer(address session, address recipient, uint256 cap, uint48 expiry)
        external returns (bytes32);
    function revokeNativeTransfer(bytes32 id) external;
    function revokeAllNativeTransfers() external;
    function redeemDelegations(bytes[] calldata contexts, bytes32[] calldata modes, bytes[] calldata executions)
        external;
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
        internal pure returns (bytes[] memory contexts, bytes32[] memory modes, bytes[] memory executions)
    {
        contexts = new bytes[](1);
        contexts[0] = abi.encode(id);
        modes = new bytes32[](1);
        executions = new bytes[](1);
        executions[0] = abi.encodePacked(target, value);
    }
}
