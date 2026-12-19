// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Types} from "../libraries/Types.sol";
import {KraktReferrals} from "./KraktReferrals.sol";

/// @title IFeeSource
/// @custom:project Krakt
/// @notice The Krakt hook, which holds every collected fee as Uniswap v4 PoolManager claims and pays them out on
/// the ledger's instruction.
interface IFeeSource {
    /// @notice Pays `amount` of `quote` to `to`. For use while the PoolManager is already unlocked, during the
    /// hook's own jobs.
    /// @param quote The quote token, or zero for native ETH.
    /// @param amount Amount to pay, in the quote token's base units.
    /// @param to The receiver.
    function redeem(address quote, uint256 amount, address to) external;

    /// @notice Pays `amount` of `quote` to `to`, unlocking the PoolManager to do so. For use outside a trade.
    /// @param quote The quote token, or zero for native ETH.
    /// @param amount Amount to pay, in the quote token's base units.
    /// @param to The receiver.
    function redeemUnlocking(address quote, uint256 amount, address to) external;

    /// @notice Pays several quote amounts to `to` in one PoolManager unlock. Zero amounts are skipped.
    /// @param quotes The quote tokens, zero for native ETH.
    /// @param amounts Amount of each quote token to pay, in its base units.
    /// @param to The receiver.
    function redeemManyUnlocking(address[] calldata quotes, uint256[] calldata amounts, address to) external;

    /// @notice Where a market's creator fees go.
    /// @param token The market's token.
    /// @return quote The market's quote token, or zero for native ETH.
    /// @return module The market's module, or zero when it has none.
    function projectFeeDestination(address token) external view returns (address quote, address module);

    /// @notice Marks a market's module busy when the module reports automatic work waiting.
    /// @param token The market's token.
    function wakeModule(address token) external;
}

/// @title IFeeModule
/// @custom:project Krakt
/// @notice A market's fee module, which is told when it receives creator fees.
interface IFeeModule {
    /// @notice Called by the fee ledger after `amount` of `asset` was paid to the module.
    /// @param asset The quote token paid, or zero for native ETH.
    /// @param amount The amount paid, in the asset's base units.
    function onProjectFeeReceived(address asset, uint256 amount) external;
}

/// @title KraktFeeVault
/// @custom:project Krakt
/// @notice Accounts for platform and creator fees in each market's quote asset.
/// @dev The hook holds PoolManager claims. This vault records the liabilities. Treasury and direct referral credits
/// are claimed by beneficiary. Creator fees accrue by market until redeemed to the registered module.
contract KraktFeeVault is Ownable {
    /// @notice Upper bound of 5,000 basis points (50%) of the platform fee for a single direct referral.
    uint16 public constant MAX_REFERRAL_SHARE_BPS = 5_000;
    /// @notice Hook that holds and redeems the PoolManager claims backing vault credits.
    address public immutable hook;
    /// @notice Registry used to resolve the trader's direct beneficiary.
    KraktReferrals public immutable referrals;
    /// @notice Receives the platform fee left after referral shares.
    address public treasury;
    /// @notice Share of platform fees credited to an eligible referrer, in basis points. Initially zero.
    uint16 public referralShareBps;
    /// @notice Creator fees a market has collected and not yet sent to its module, in the market's quote base
    /// units.
    mapping(address token => uint256 amount) public projectOwed;
    /// @dev What each beneficiary is owed in each quote token, in its base units.
    mapping(address quote => mapping(address beneficiary => uint256 amount)) private _owed;

    /// @notice Emitted when a trade creates a nonzero direct referral credit.
    /// @param token Market token traded.
    /// @param trader Trader reported by the trusted router.
    /// @param referrer Beneficiary resolved by the registry.
    /// @param quote Quote asset, or zero for ETH.
    /// @param amount Credit in quote base units.
    event ReferralCredited(address indexed token, address indexed trader, address indexed referrer, address quote, uint256 amount);

    /// @notice A market's creator fees were sent to its module.
    /// @param token The market's token.
    /// @param module The market's module, which received the payment.
    /// @param quote The quote token paid, or zero for native ETH.
    /// @param amount The amount sent, in quote token base units.
    event ProjectFeePaid(address indexed token, address indexed module, address indexed quote, uint256 amount);

    /// @notice The module received creator fees but its `onProjectFeeReceived` call reverted. The payment itself
    /// stands.
    /// @param token The market's token.
    /// @param module The market's module.
    event ModuleCallbackFailed(address indexed token, address indexed module);

    /// @notice A beneficiary claimed what it is owed.
    /// @param quote The quote token claimed, or zero for native ETH.
    /// @param beneficiary The beneficiary that claimed.
    /// @param to The receiver the beneficiary chose.
    /// @param amount The amount claimed, in quote token base units.
    event QuoteClaimed(address indexed quote, address indexed beneficiary, address indexed to, uint256 amount);

    /// @notice The treasury was changed.
    /// @param treasury The new treasury.
    event TreasurySet(address indexed treasury);

    /// @notice Emitted when the owner changes the direct share.
    /// @param shareBps New share of the platform fee in basis points.
    event ReferralShareSet(uint16 shareBps);

    /// @notice A caller other than the hook calls a hook-only function.
    error NotHook();
    /// @notice An address argument is zero, a claim list is empty, or a referral split is out of range.
    error InvalidValue();
    /// @notice A claim finds nothing owed.
    error NothingToClaim();

    /// @dev Reverts with `NotHook` unless the caller is `hook`.
    modifier onlyHook() {
        if (msg.sender != hook) revert NotHook();
        _;
    }

    /// @notice Creates the ledger.
    /// @dev Reverts with `InvalidValue` when the hook, the referral registry or the treasury is zero.
    /// @param owner_ The owner, who may change the treasury and the referral split.
    /// @param hook_ The Krakt hook.
    /// @param referrals_ The referral registry.
    /// @param treasury_ The first treasury.
    constructor(address owner_, address hook_, KraktReferrals referrals_, address treasury_) Ownable(owner_) {
        if (hook_ == address(0) || treasury_ == address(0) || address(referrals_) == address(0)) revert InvalidValue();
        hook = hook_;
        referrals = referrals_;
        treasury = treasury_;
    }

    /// @notice Changes the address that receives the platform fee left after referral shares.
    /// @dev Only the owner. Applies to fees recorded from then on. What the old treasury is owed stays with it.
    /// @param treasury_ The new treasury. Must not be zero.
    function setTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert InvalidValue();
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    /// @notice Sets how much of each platform fee goes to the direct referrer.
    /// @dev Owner only. Setting zero stops new credits without changing existing balances or registry bindings.
    /// @param shareBps Basis points of the platform fee, capped at 5,000 (50%).
    function setReferralShare(uint16 shareBps) external onlyOwner {
        if (shareBps > MAX_REFERRAL_SHARE_BPS) revert InvalidValue();
        referralShareBps = shareBps;
        emit ReferralShareSet(shareBps);
    }

    /// @notice Accrues one trade's fees and reports whether a creator payout is due.
    /// @dev Only the hook may record fees. The registry resolves the trader's direct referrer. The credit rounds
    /// down and the treasury receives the remainder. A missing beneficiary leaves the entire platform fee with the
    /// treasury.
    /// @param token The market's token.
    /// @param quote The market's quote token, or zero for native ETH.
    /// @param trader The trader, or zero when unknown.
    /// @param referrer Unused compatibility argument. Only the registry determines the beneficiary.
    /// @param platformFee Platform fee of the trade, in quote base units.
    /// @param projectFee Creator fee of the trade, in quote base units.
    /// @param projectThreshold Pending creator fees, in quote base units, at which the module payment becomes due.
    /// Zero never makes it due here.
    /// @return workWaiting True if this trade added creator fees and the updated balance meets a nonzero threshold.
    function record(
        address token,
        address quote,
        address trader,
        address referrer,
        uint256 platformFee,
        uint256 projectFee,
        uint256 projectThreshold
    ) external onlyHook returns (bool workWaiting) {
        // Preserve the named ABI input but discard it. Only the registry can select a beneficiary.
        referrer;
        uint256 projAfter;
        if (projectFee != 0) {
            projAfter = projectOwed[token] + projectFee;
            projectOwed[token] = projAfter;
        }
        if (platformFee != 0) {
            uint256 reward;
            address beneficiary;
            if (referralShareBps != 0 && trader != address(0)) {
                beneficiary = referrals.resolve(trader);
                if (beneficiary != address(0)) reward = platformFee * referralShareBps / Types.BPS;
            }
            _owed[quote][treasury] += platformFee - reward;
            if (reward != 0) {
                _owed[quote][beneficiary] += reward;
                emit ReferralCredited(token, trader, beneficiary, quote, reward);
            }
        }
        workWaiting = projAfter >= projectThreshold && projectThreshold != 0;
    }

    /// @notice Sends a market's creator fees to its module once they reach `threshold`, then notifies the module.
    /// @dev Only the hook, as the first step of a trade's fee jobs, while the PoolManager is unlocked. Returns
    /// false without effect when the balance is below `threshold` or `module` is zero. A reverting module callback
    /// does not undo the payment. It emits `ModuleCallbackFailed`. With a zero threshold the call pays even when
    /// nothing is owed.
    /// @param token The market's token.
    /// @param quote The market's quote token, or zero for native ETH.
    /// @param module The market's module.
    /// @param threshold Smallest balance to pay, in quote token base units.
    /// @return True when a payment was made.
    function payModule(address token, address quote, address module, uint256 threshold) external onlyHook returns (bool) {
        uint256 amount = projectOwed[token];
        if (amount < threshold || module == address(0)) return false;
        projectOwed[token] = 0;
        IFeeSource(hook).redeem(quote, amount, module);
        emit ProjectFeePaid(token, module, quote, amount);
        try IFeeModule(module).onProjectFeeReceived(quote, amount) {}
        catch {
            emit ModuleCallbackFailed(token, module);
        }
        return true;
    }

    /// @notice Sends pending creator fees to the registered module without waiting for the threshold.
    /// @dev Anyone can call outside a PoolManager unlock. The vault redeems the balance through the hook and
    /// requests a work check after notifying the module.
    /// @param token The market's token.
    /// @return amount The amount sent, in quote token base units.
    function flushProjectFees(address token) external returns (uint256 amount) {
        amount = projectOwed[token];
        if (amount == 0) return 0;
        (address quote, address module) = IFeeSource(hook).projectFeeDestination(token);
        if (module == address(0)) return 0;
        projectOwed[token] = 0;
        IFeeSource(hook).redeemUnlocking(quote, amount, module);
        emit ProjectFeePaid(token, module, quote, amount);
        try IFeeModule(module).onProjectFeeReceived(quote, amount) {}
        catch {
            emit ModuleCallbackFailed(token, module);
        }
        IFeeSource(hook).wakeModule(token);
    }

    /// @notice Pays the caller's whole balance in `quote` to `to`, with no minimum.
    /// @dev Anyone owed may call. Reverts when `to` is zero or nothing is owed. State is cleared before the
    /// payment. Opens a pool manager unlock, so it cannot run inside a trade.
    /// @param quote The quote token, or zero for native ETH.
    /// @param to The receiver.
    /// @return amount The amount paid, in quote token base units.
    function claimQuote(address quote, address to) external returns (uint256 amount) {
        if (to == address(0)) revert InvalidValue();
        amount = _owed[quote][msg.sender];
        if (amount == 0) revert NothingToClaim();
        _owed[quote][msg.sender] = 0;
        emit QuoteClaimed(quote, msg.sender, to, amount);
        IFeeSource(hook).redeemUnlocking(quote, amount, to);
    }

    /// @notice Pays the caller's whole balance in each of `quotes` to `to` in one PoolManager unlock.
    /// @dev Quote tokens with nothing owed, and repeats, are skipped. Reverts when `to` is zero, `quotes` is empty,
    /// or nothing is owed in any of them.
    /// @param quotes The quote tokens, zero for native ETH.
    /// @param to The receiver.
    /// @return amounts The amount paid in each quote token, in its base units, in the order of `quotes`.
    function claimQuotes(address[] calldata quotes, address to) external returns (uint256[] memory amounts) {
        if (to == address(0) || quotes.length == 0) revert InvalidValue();
        amounts = new uint256[](quotes.length);
        bool any;
        for (uint256 i; i < quotes.length; ++i) {
            address q = quotes[i];
            uint256 amt = _owed[q][msg.sender];
            if (amt == 0) continue;
            _owed[q][msg.sender] = 0;
            amounts[i] = amt;
            any = true;
            emit QuoteClaimed(q, msg.sender, to, amt);
        }
        if (!any) revert NothingToClaim();
        IFeeSource(hook).redeemManyUnlocking(quotes, amounts, to);
    }

    /// @notice What `beneficiary` is owed in `quote`.
    /// @param quote The quote token, or zero for native ETH.
    /// @param beneficiary The beneficiary.
    /// @return The amount, in quote token base units.
    function quoteOwed(address quote, address beneficiary) external view returns (uint256) {
        return _owed[quote][beneficiary];
    }

    /// @notice What `beneficiary` is owed in native ETH.
    /// @param beneficiary The beneficiary.
    /// @return The amount, in wei.
    function nativeOwed(address beneficiary) external view returns (uint256) {
        return _owed[address(0)][beneficiary];
    }

    /// @notice Checks whether pending creator fees reach the job threshold.
    /// @dev The quote argument is unused because creator fees are keyed by market.
    /// @param token The market's token.
    /// @param threshold The market's job threshold, in quote base units.
    /// @return True when the module payment is due.
    function hasWork(address token, address, uint256 threshold) external view returns (bool) {
        return projectOwed[token] >= threshold;
    }

    /// @notice Checks whether pending creator fees reach the supplied overdue limit.
    /// @dev The quote argument is unused because creator fees are keyed by market.
    /// @param token The market's token.
    /// @param limit The level that counts as overdue, in quote base units.
    /// @return True when the pending creator fees are at or above `limit`.
    function overdue(address token, address, uint256 limit) external view returns (bool) {
        return projectOwed[token] >= limit;
    }
}
