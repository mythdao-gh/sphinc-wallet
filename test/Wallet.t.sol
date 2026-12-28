// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {Test} from "forge-std/Test.sol";
import {IERC1271} from "openzeppelin-contracts/contracts/interfaces/IERC1271.sol";
import {UpgradeableBeacon} from "openzeppelin-contracts/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {Wallet} from "../src/Wallet.sol";
import {WalletProxy} from "../src/WalletProxy.sol";
import {WalletProvider} from "../src/WalletProvider.sol";
import {SLHDSA} from "slhdsa-solidity/SLHDSA.sol";

/// Tests for the SLH-DSA smart account.
/// Signature vectors: the vendored library's SHA2-128s differential set (deterministic
/// signatures over 32-byte messages, empty context), which is itself pinned to NIST ACVP.
contract WalletTest is Test {
    string internal constant VECTORS = "lib/slhdsa-solidity/test/vectors/sha2-128s.json";

    address internal beacon;
    Wallet internal wallet;

    bytes internal pk;
    bytes internal message;
    bytes internal sig;

    function setUp() public {
        // Vector 1: 32-byte message, empty context — exactly the shape the wallet signs.
        _loadVector(1);
        assertEq(pk.length, 32, "SHA2-128s pk must be 2n = 32 bytes");
        assertEq(message.length, 32, "vector message must be 32 bytes");
        assertEq(sig.length, 7856, "SHA2-128s signature length");
        // G-6: the wallet implementation lives behind a MultiBeacon id
        WalletProvider provider = new WalletProvider(address(this));
        beacon = address(provider.beacon());
        wallet = Wallet(payable(address(new WalletProxy(beacon, pk))));
    }

    function _loadVector(uint256 index) internal {
        string memory json = vm.readFile(VECTORS);
        pk = vm.parseJsonBytes(json, string.concat(".diff[", vm.toString(index), "].pk"));
        message = vm.parseJsonBytes(json, string.concat(".diff[", vm.toString(index), "].message"));
        sig = vm.parseJsonBytes(json, string.concat(".diff[", vm.toString(index), "].signature"));
    }

    /// B-1 regression: a 32-byte pk initializes; other lengths revert in the initializer.
    /// Before the fix the constructor demanded 64 bytes, which the library's set-0
    /// verification (pk = 2n = 32 bytes) always rejects, silently disabling SLH-DSA.
    function test_initialize_pubkey_length() public {
        // 64- and 31-byte keys are rejected at deployment.
        vm.expectRevert();
        new WalletProxy(address(beacon), new bytes(64));
        vm.expectRevert();
        new WalletProxy(address(beacon), new bytes(31));

        // Re-initialization after deployment is blocked by the initializer guard.
        vm.expectRevert();
        wallet._initialize(pk);
    }

    /// The library itself rejects wrong pk lengths; pinned so the wallet's 32-byte rule and
    /// the library's set-0 rule can never drift apart again.
    function test_library_rejects_wrong_pk_length() public view {
        assertFalse(SLHDSA.verify(0, new bytes(64), message, sig));
        assertTrue(SLHDSA.verify(0, pk, message, sig));
    }

    /// End-to-end SLH-DSA validation through the account (differential vector).
    function test_slhdsa_signature_validates() public {
        assertTrue(wallet.isValidSignature(bytes32(message), sig) == IERC1271.isValidSignature.selector);
    }

    /// A flipped signature byte, or a different message, does not validate.
    function test_slhdsa_rejects_tampering() public {
        bytes memory tampered = abi.encodePacked(sig);
        tampered[100] ^= 0x01;
        assertFalse(wallet.isValidSignature(bytes32(message), tampered) == IERC1271.isValidSignature.selector);
        assertFalse(
            wallet.isValidSignature(bytes32(keccak256("other")), sig) == IERC1271.isValidSignature.selector
        );
    }

    /// ERC-1271: the success magic is the interface constant, never msg.sig (B-6), and the
    /// failure magic is 0xffffffff.
    function test_erc1271_magic_values() public {
        assertEq(IERC1271.isValidSignature.selector, bytes4(0x1626ba7e));
        assertEq(wallet.isValidSignature(bytes32(message), sig), IERC1271.isValidSignature.selector);
        assertEq(wallet.isValidSignature(bytes32(uint256(1)), sig), bytes4(0xffffffff));
    }

    /// Presig path: a pre-registered (hash, signature) pair validates without SLH-DSA.
    /// The presig index binds the account address, so presigs do not replay across wallets.
    function test_presig_validates() public {
        bytes32 hash = keccak256("order");
        bytes memory fakeSig = hex"beef";
        vm.prank(address(wallet));
        wallet.createPresigs(_presigInput(hash, fakeSig));
        assertTrue(wallet.isValidSignature(hash, fakeSig) == IERC1271.isValidSignature.selector);

        // A different signature for the same hash is not pre-approved...
        assertFalse(wallet.isValidSignature(hash, hex"cafe") == IERC1271.isValidSignature.selector);
        // ...until its presig is added separately.
        vm.prank(address(wallet));
        wallet.createPresigs(_presigInput(hash, hex"cafe"));
        assertTrue(wallet.isValidSignature(hash, hex"cafe") == IERC1271.isValidSignature.selector);
    }

    /// A presig for one wallet does not validate on another wallet (address-bound index).
    function test_presigs_are_address_bound() public {
        bytes32 hash = keccak256("order");
        bytes memory fakeSig = hex"beef";
        vm.prank(address(wallet));
        wallet.createPresigs(_presigInput(hash, fakeSig));

        Wallet other = Wallet(payable(address(new WalletProxy(address(beacon), pk))));
        assertFalse(other.isValidSignature(hash, fakeSig) == IERC1271.isValidSignature.selector);
    }

    /// Only the account itself may mint presigs.
    function test_presigs_only_self() public {
        vm.expectRevert();
        wallet.createPresigs(_presigInput(bytes32(uint256(1)), hex"01"));
    }

    /// Mirrors _rawSignatureValidation's index: keccak256(hash ‖ address(this) ‖ signature),
    /// encoded as one 32-byte word, which createPresigs consumes in 32-byte chunks.
    function _presigInput(bytes32 hash, bytes memory s) internal view returns (bytes memory) {
        return abi.encodePacked(keccak256(abi.encodePacked(hash, address(wallet), s)));
    }
}
