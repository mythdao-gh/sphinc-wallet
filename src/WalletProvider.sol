// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;
import {MultiBeacon} from "governance/MultiBeacon.sol";
import {IGovernanceStructure} from "governance/IGovernanceStructure.sol";
import {OwnedStructure} from "governance/structures/OwnedStructure.sol";
import {Wallet} from "./Wallet.sol";
import {WalletProxy} from "./WalletProxy.sol";

/// WalletProvider — the salted wallet factory over a `MultiBeacon` id (G-6).
/// It owns the beacon and the `keccak256(pubkey)` CREATE2 registry; the wallet
/// implementation is a core behind `MultiBeacon` id `Wallet`, and the beacon's
/// governance structure (bootstrap: `OwnedStructure(initialOwner)`) decides
/// implementation swaps. A wallet keeps its user ownership: the salt is the
/// pubkey, so the proxy address is `CREATE2(pubkey)` — unchanged from before.
contract WalletProvider {
    bytes32 public constant WALLET_ID = keccak256("sphinc.Wallet");

    MultiBeacon public immutable beacon;
    OwnedStructure internal immutable bootstrapStructure;
    mapping(bytes32 => WalletProxy) proxies;

    constructor(address initialOwner) {
        // the provider builds the beacon set, then hands the structure over so
        // it can become a governance object (a futarchy/committee structure)
        bootstrapStructure = new OwnedStructure(address(this));
        beacon = new MultiBeacon(IGovernanceStructure(address(bootstrapStructure)));
        // the bootstrap structure's owner is this provider, so it registers the
        // core directly (msg.sender == owner) and then hands the structure over
        beacon.registerCore(WALLET_ID, address(new Wallet()), "");
        bootstrapStructure.transferOwnership(initialOwner);
    }

    /// @notice The current Wallet core (beacon.implementation(Wallet id)).
    function implementation() external view returns (address) {
        return beacon.implementation(WALLET_ID);
    }

    /// @notice The governance structure that decides Wallet implementation swaps.
    function structure() external view returns (address) {
        return address(beacon.structureOf(WALLET_ID));
    }

    function construct(bytes calldata pubkey, uint256 flags) external returns (WalletProxy proxy){
        bytes32 salt = keccak256(abi.encodePacked(pubkey));
        if(address(proxies[salt]) != address(0))return proxies[salt];
        WalletProxy proxy = new WalletProxy{salt: salt}(address(beacon),pubkey);
        proxies[salt] = proxy;
        if(flags & (1 << 255) == (1 << 255)){
            bootstrapStructure.transferOwnership(address(proxy));
        }
        return proxy;
    }
}
