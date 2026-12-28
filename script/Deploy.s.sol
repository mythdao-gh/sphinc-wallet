// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {Wallet} from "../src/Wallet.sol";
import {WalletProxy} from "../src/WalletProxy.sol";
import {WalletProvider} from "../src/WalletProvider.sol";

/// Deploys the WalletProvider beacon (owner = OWNER) and, optionally, a first
/// WalletProxy for PUBKEY.
///
/// OWNER — beacon upgrade authority; recommended a Safe or another multisig the
///         deploy key only participates in. Empty/unset means the broadcaster.
/// PUBKEY — hex SLH-DSA-SHA2-128s public key (32 bytes); empty skips wallet creation.
/// SALT   — optional CREATE2 salt for the beacon proxy (hex used as-is, otherwise
///          keccak256'd). WalletProxies are salted by pubkey inside the provider
///          flow (newCellProxy-style); the first wallet here uses the beacon's
///          default (non-salted) deployment.
contract DeployScript is Script {
    function run() external returns (WalletProvider provider) {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        string memory ownerText = vm.envOr("OWNER", string(""));
        address owner = bytes(ownerText).length == 0 ? vm.addr(deployerKey) : vm.parseAddress(ownerText);
        require(owner != address(0), "OWNER must not be the zero address");
        string memory pubkeyText = vm.envOr("PUBKEY", string(""));
        bytes memory saltText = bytes(vm.envOr("SALT", string("")));

        vm.startBroadcast();

        if (saltText.length == 66 && saltText[0] == "0" && saltText[1] == "x") {
            bytes32 salt = vm.parseBytes32(string(saltText));
            provider = WalletProvider(create2DeployWalletProvider(salt, owner));
            console2.log("beacon salt", vm.toString(salt));
        } else if (saltText.length != 0) {
            bytes32 salt = keccak256(saltText);
            provider = WalletProvider(create2DeployWalletProvider(salt, owner));
            console2.log("beacon salt", vm.toString(salt));
        } else {
            provider = new WalletProvider(owner);
        }

        if (bytes(pubkeyText).length != 0) {
            bytes memory pubkey = vm.parseBytes(pubkeyText);
            require(pubkey.length == 32, "PUBKEY must be 32 bytes (SLH-DSA-SHA2-128s pk)");
            WalletProxy wallet = new WalletProxy(address(provider.beacon()), pubkey);
            console2.log("first wallet", address(wallet));
        }

        vm.stopBroadcast();

        if (owner.code.length != 0) {
            console2.log("owner is a contract (e.g. a Safe); make sure its signers control it");
        }
        console2.log("WalletProvider (beacon)", address(provider));
        console2.log("beacon owner", owner);
    }

    /// CREATE2-deploys the beacon proxy: initcode = WalletProvider creation code ++ owner.
    function create2DeployWalletProvider(bytes32 salt, address owner) internal returns (address addr) {
        bytes memory initCode = abi.encodePacked(type(WalletProvider).creationCode, abi.encode(owner));
        addr = create2(salt, initCode);
        require(addr.code.length != 0, "WalletProvider CREATE2 failed");
    }

    /// Test hook: the raw CREATE2 the salted path uses.
    function exposedCreate2(bytes32 salt, bytes memory initCode) external returns (address addr) {
        return create2(salt, initCode);
    }

    function create2(bytes32 salt, bytes memory initCode) internal returns (address addr) {
        assembly {
            addr := create2(0, add(initCode, 0x20), mload(initCode), salt)
        }
    }
}
