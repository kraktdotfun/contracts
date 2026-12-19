// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @title KraktReferrals
/// @custom:project Krakt
/// @notice Records one permanent direct referrer per trader.
/// @dev The owner can suspend resolution and new bindings without erasing existing relationships. The fee vault
/// determines the share and credits only the direct beneficiary.
contract KraktReferrals is Ownable {
    /// @notice True when the registry accepts new bindings and resolves existing ones.
    bool public enabled;

    /// @notice Stored referrer, including while the program is disabled. Use resolve for fee attribution.
    mapping(address => address) public referrerOf;

    /// @notice Accounts permitted to request a binding on behalf of a trader.
    mapping(address => bool) public authorizedBinder;

    /// @notice Emitted when the owner sets the program status.
    /// @param enabled Whether binding and resolution are active.
    event ReferralProgramSet(bool enabled);

    /// @notice Emitted once when a trader acquires a direct referrer.
    /// @param trader Account whose trades may generate credits.
    /// @param referrer Account eligible for the direct share.
    event ReferralBound(address indexed trader, address indexed referrer);

    /// @notice Emitted when the owner changes a binder's permission.
    /// @param binder Account whose permission was set.
    /// @param authorized Whether the account may bind for traders.
    event BinderSet(address indexed binder, bool authorized);

    /// @notice A binder address was zero or a proposed direct relationship was invalid.
    error InvalidReferral();

    /// @notice A trader requested a binding while the program was disabled.
    error ReferralUnavailable();

    /// @notice The caller already has a permanent referrer.
    error AlreadyBound();

    /// @notice Creates a disabled registry with no authorized binders.
    /// @param owner_ Account allowed to manage the switch and binder permissions.
    constructor(address owner_) Ownable(owner_) {}

    /// @notice Enables or suspends new bindings and fee attribution.
    /// @dev Owner only. Existing bindings and earned fee balances are preserved.
    /// @param active Whether the program should be active.
    function setEnabled(bool active) external onlyOwner {
        enabled = active;
        emit ReferralProgramSet(active);
    }

    /// @notice Grants or revokes permission to bind on behalf of traders.
    /// @dev Owner only. Revocation leaves previously recorded bindings intact.
    /// @param binder Nonzero account, typically the launch router.
    /// @param authorized True to grant permission.
    function setAuthorizedBinder(address binder, bool authorized) external onlyOwner {
        if (binder == address(0)) revert InvalidReferral();
        authorizedBinder[binder] = authorized;
        emit BinderSet(binder, authorized);
    }

    /// @notice Permanently associates the caller with a direct referrer.
    /// @dev Requires an active program. Rejects zero addresses, self-referrals, reciprocal pairs and replacement of
    /// an existing binding.
    /// @param referrer Account to credit on eligible trades.
    function bind(address referrer) external {
        if (!enabled) revert ReferralUnavailable();
        if (referrerOf[msg.sender] != address(0)) revert AlreadyBound();
        if (!_bind(msg.sender, referrer)) revert InvalidReferral();
    }

    /// @notice Attempts to bind a trader to a permanent direct referrer.
    /// @dev Only authorized binders can create a relationship. A disabled program, unauthorized caller, invalid
    /// pair or existing binding returns false so the router can continue the purchase.
    /// @param trader Account placing the order.
    /// @param referrer Proposed direct beneficiary.
    /// @return True only if this call stored a new binding.
    function tryBind(address trader, address referrer) external returns (bool) {
        if (!enabled || !authorizedBinder[msg.sender]) return false;
        return _bind(trader, referrer);
    }

    /// @notice Returns the referrer eligible for a new fee credit.
    /// @param trader Account attributed to the swap.
    /// @return Direct referrer, or zero if the program is disabled or the trader has no binding.
    function resolve(address trader) external view returns (address) {
        return enabled && trader != address(0) ? referrerOf[trader] : address(0);
    }

    /// @dev Reject a direct two-way relationship without traversing the referral graph. Settlement never follows a
    /// second edge.
    function _bind(address trader, address referrer) private returns (bool) {
        if (trader == address(0) || referrer == address(0) || trader == referrer || referrerOf[trader] != address(0)) return false;

        if (referrerOf[referrer] == trader) return false;
        referrerOf[trader] = referrer;
        emit ReferralBound(trader, referrer);
        return true;
    }
}
