// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {NativeDelegation} from "./NativeDelegation.sol";

interface ISafeNativeExecutor {
    function isModuleEnabled(address module) external view returns (bool);
    function execTransactionFromModule(address to, uint256 value, bytes calldata data, uint8 operation)
        external
        returns (bool);
}

/// @notice Non-upgradeable module bound to one Safe. Uses the Safe 1.4.1 module interface.
/// @dev Deploy a fresh module per installation. Revoke its epoch before disabling a module
/// if it might be installed again. Do not enable for a Safe whose code has not been verified.
contract SafeNativeDelegation is NativeDelegation {
    ISafeNativeExecutor public immutable safe;

    constructor(ISafeNativeExecutor safe_) {
        if (address(safe_).code.length == 0) revert InvalidNativeGrant();
        safe = safe_;
    }

    function _grantingEnabled() internal view override returns (bool) {
        return safe.isModuleEnabled(address(this));
    }

    function _grantingAccount() internal view override returns (address) {
        return address(safe);
    }

    function _sendNative(address target, uint256 value) internal override {
        // CALL with empty calldata, never delegatecall. The Safe itself verifies module enablement.
        if (!safe.execTransactionFromModule(target, value, "", 0)) revert NativeTransferFailed();
    }
}
