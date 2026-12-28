// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;
import {GovernedProxy} from "governance/GovernedProxy.sol";

/// WalletProxy — a `GovernedProxy` over the `MultiBeacon` id `sphinc.Wallet`,
/// salted by the pubkey (the address is CREATE2(pubkey), as before) and
/// initialized atomically with `_initialize(pubkey)`.
contract WalletProxy is GovernedProxy {
    bytes32 internal constant WALLET_ID = keccak256("sphinc.Wallet");

    constructor(address beacon, bytes memory pubkey)
        GovernedProxy(beacon, WALLET_ID, abi.encodeWithSignature("_initialize(bytes)", pubkey))
    {}
}
