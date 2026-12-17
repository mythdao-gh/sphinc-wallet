// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

/// @notice ERC-7710 manager for a single permission profile: capped native transfers.
/// The account explicitly registers each grant through its existing authorized execution path.
abstract contract NativeDelegation {
    bytes32 private constant BATCH = bytes32(uint256(1) << 248);
    bytes32 private constant SLOT = keccak256("gkgo.sphinc.native-delegation.v1");
    uint256 public constant MAX_NATIVE_GRANT_LIFETIME = 30 days;
    uint256 public constant MAX_NATIVE_REDEMPTION_CALLS = 32;

    struct Grant {
        address session;
        uint48 expiry;
        address recipient;
        uint256 chainId;
        uint256 remaining;
        uint256 epoch;
    }

    struct State {
        uint256 nonce;
        uint256 epoch;
        bool redeeming;
        mapping(bytes32 => Grant) grants;
    }

    struct Execution {
        address target;
        uint256 value;
        bytes callData;
    }

    error DelegationUnauthorized();
    error InvalidNativeGrant();
    error InvalidRedemption();
    error NativeTransferFailed();

    event NativeTransferGranted(
        bytes32 indexed id, address indexed session, address indexed recipient, uint256 cap, uint48 expiry
    );
    event NativeTransferRedeemed(bytes32 indexed id, uint256 value, uint256 remaining);
    event NativeTransferRevoked(bytes32 indexed id);
    event NativeTransferEpochRevoked(uint256 nextEpoch);

    /// @dev The granting account must authorize registration or revocation.
    modifier onlyDelegatingAccount() {
        if (msg.sender != _grantingAccount() || _state().redeeming) revert DelegationUnauthorized();
        _;
    }

    function grantNativeTransfer(address session, address recipient, uint256 cap, uint48 expiry)
        external
        onlyDelegatingAccount
        returns (bytes32 id)
    {
        address grantor = _grantingAccount();
        if (!_grantingEnabled()) revert DelegationUnauthorized();
        if (
            session == address(0) || session == grantor || recipient == address(0) || recipient == grantor
                || recipient == address(this) || cap == 0 || expiry <= block.timestamp
                || expiry > block.timestamp + MAX_NATIVE_GRANT_LIFETIME
        ) revert InvalidNativeGrant();
        State storage s = _state();
        id = keccak256(abi.encode(block.chainid, address(this), ++s.nonce));
        s.grants[id] = Grant(session, expiry, recipient, block.chainid, cap, s.epoch);
        emit NativeTransferGranted(id, session, recipient, cap, expiry);
    }

    function revokeNativeTransfer(bytes32 id) external onlyDelegatingAccount {
        State storage s = _state();
        if (s.grants[id].session == address(0)) revert InvalidNativeGrant();
        delete s.grants[id];
        emit NativeTransferRevoked(id);
    }

    /// @notice Permanently invalidate every current context; new grants need fresh approval.
    function revokeAllNativeTransfers() external onlyDelegatingAccount {
        emit NativeTransferEpochRevoked(++_state().epoch);
    }

    function nativeTransferEpoch() external view returns (uint256) {
        return _state().epoch;
    }

    function nativeTransferGrant(bytes32 id) external view returns (Grant memory grant, bool active) {
        State storage s = _state();
        grant = s.grants[id];
        active = _active(s, grant) && grant.remaining != 0 && _grantingEnabled();
    }

    /// @notice Implements the ERC-7710 redemption ABI with ERC-7579 default single and batch CALL modes.
    /// @dev Context is exactly abi.encode(grantId). No value is accepted from the redeemer.
    function redeemDelegations(bytes[] calldata contexts, bytes32[] calldata modes, bytes[] calldata executions)
        external
    {
        if (!_grantingEnabled()) revert DelegationUnauthorized();
        State storage s = _state();
        uint256 len = contexts.length;
        if (
            s.redeeming || len == 0 || len > MAX_NATIVE_REDEMPTION_CALLS || len != modes.length
                || len != executions.length
        ) {
            revert InvalidRedemption();
        }
        s.redeeming = true;
        uint256 count;
        for (uint256 i; i < len; ++i) {
            if (contexts[i].length != 32) revert InvalidRedemption();
            bytes32 id = bytes32(contexts[i]);
            Grant storage grant = s.grants[id];
            if (!_active(s, grant) || grant.session != msg.sender) revert DelegationUnauthorized();
            count += _redeem(id, grant, modes[i], executions[i], MAX_NATIVE_REDEMPTION_CALLS - count);
        }
        s.redeeming = false;
    }

    function _redeem(bytes32 id, Grant storage grant, bytes32 mode, bytes calldata execution, uint256 available)
        private
        returns (uint256 count)
    {
        if (mode == bytes32(0)) {
            if (available == 0 || execution.length != 52) revert InvalidRedemption();
            _transfer(id, grant, address(bytes20(execution[:20])), uint256(bytes32(execution[20:52])));
            return 1;
        }
        if (mode != BATCH) revert InvalidRedemption();
        Execution[] memory calls = abi.decode(execution, (Execution[]));
        count = calls.length;
        if (count == 0 || count > available) revert InvalidRedemption();
        for (uint256 j; j < count; ++j) {
            if (calls[j].callData.length != 0) revert InvalidRedemption();
            _transfer(id, grant, calls[j].target, calls[j].value);
        }
    }

    function _transfer(bytes32 id, Grant storage grant, address target, uint256 value) private {
        if (target != grant.recipient || value == 0 || value > grant.remaining) revert InvalidRedemption();
        grant.remaining -= value;
        _sendNative(target, value);
        emit NativeTransferRedeemed(id, value, grant.remaining);
    }

    function _grantingEnabled() internal view virtual returns (bool) {
        return true;
    }

    function _grantingAccount() internal view virtual returns (address) {
        return address(this);
    }

    function _sendNative(address target, uint256 value) internal virtual {
        (bool ok,) = target.call{value: value}("");
        if (!ok) revert NativeTransferFailed();
    }

    function _active(State storage s, Grant memory grant) private view returns (bool) {
        return grant.session != address(0) && grant.chainId == block.chainid && grant.epoch == s.epoch
            && block.timestamp < grant.expiry;
    }

    function _state() private pure returns (State storage s) {
        bytes32 slot = SLOT;
        assembly ("memory-safe") {
            s.slot := slot
        }
    }
}
