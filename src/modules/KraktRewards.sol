// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IExttload} from "@uniswap/v4-core/src/interfaces/IExttload.sol";
import {NonzeroDeltaCount} from "@uniswap/v4-core/src/libraries/NonzeroDeltaCount.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {Types} from "../libraries/Types.sol";
import {KraktLiquidity} from "../market/KraktLiquidity.sol";
import {RewardBase} from "../tokens/RewardBase.sol";

/// @title IHookWake
/// @custom:project Krakt
/// @notice The `KraktHook` call that marks a market's module busy when it has automatic work waiting.
interface IHookWake {
    /// @notice Marks the module of `token` busy when it reports work waiting, so the next trade runs it.
    /// @param token The market token.
    function wakeModule(address token) external;
}

/// @title IFeeLedgerFlush
/// @custom:project Krakt
/// @notice The `KraktFeeVault` call that sends a market's pending creator fees to its module.
interface IFeeLedgerFlush {
    /// @notice Sends every pending creator fee of `token` to its module, with no minimum.
    /// @dev Anyone may call. Opens its own pool manager unlock, so it cannot run inside a trade.
    /// @param token The market token.
    /// @return amount Quote amount sent, in quote base units. Zero when nothing is pending or the market has no
    /// module.
    function flushProjectFees(address token) external returns (uint256 amount);
}

/// @title KraktRewards
/// @custom:project Krakt
/// @notice Allocates a market's creator fees among payout wallets, token holders or a verified social account.
/// @dev Each market uses a clone with immutable launch arguments. Fees are accounted in raw quote units. Automatic
/// payouts are bounded, and beneficiaries can claim outstanding credits directly.
contract KraktRewards is ReentrancyGuardTransient {
    /// @notice Protocol release this module belongs to.
    uint8 public constant PROTOCOL_RELEASE = Types.PROTOCOL_RELEASE;
    /// @notice Maximum number of wallets sharing the payout portion of creator fees.
    uint256 public constant MAX_RECIPIENTS = 5;
    /// @dev Minimum time from launch to a change of recipients or a permanent conversion to holder rewards.
    uint256 private constant REDIRECT_DELAY = 24 hours;
    /// @dev Byte offset immediately after the minimal proxy runtime.
    uint256 private constant ARGS_OFFSET = 0x2d;
    /// @dev Expected runtime size of the proxy and its six immutable argument words.
    uint256 private constant CLONE_SIZE = 0xed;
    /// @dev Most holders paid in one automatic round that has at least `LARGE_ROUND_GAS` to spend (a `poke`).
    uint256 private constant AUTO_HOLDERS = 25;
    /// @dev Multiple of `minPayout` of new rewards on a stream, since its last restart, that starts its holder
    /// scans again once a full pass found nobody payable. Holder rounds then run in bursts instead of after every
    /// small fee hand-over. Anyone owed less than the minimum claims at any time.
    uint256 private constant HOLDER_ROUND_RESTART = 10;
    /// @dev Most holders paid in a round that rides inside a trade, so the trade stays cheap.
    uint256 private constant TRADE_HOLDERS = 2;
    /// @dev Most holder-list entries scanned in a round that rides inside a trade.
    uint256 private constant TRADE_SCAN = 6;
    /// @dev Gas a round must have left to use the large limits. A job inside a trade gets the hook's `JOB_GAS`, far
    /// below this.
    uint256 private constant LARGE_ROUND_GAS = 1_500_000;
    /// @dev Gas kept available for each holder added to a round, so the payments that follow can complete.
    uint256 private constant GAS_PER_HOLDER = 60_000;
    /// @dev Budget for an ETH transfer, including possible account creation and failed-payment accounting.
    uint256 private constant GAS_PER_NATIVE_HOLDER = 120_000;
    /// @dev Most holder-list entries scanned in one automatic round that has at least `LARGE_ROUND_GAS` to spend.
    uint256 private constant AUTO_SCAN = 40;
    /// @dev Gas kept back so a bounded loop can finish its bookkeeping and return.
    uint256 private constant AUTO_GAS_RESERVE = 140_000;
    /// @dev Forward only the EVM value-transfer stipend during automatic ETH payouts. A wallet needing more gas can
    /// claim separately.
    uint256 private constant AUTO_NATIVE_GAS = 0;
    /// @dev Gas forwarded to the token for an automatic ERC-20 payment.
    uint256 private constant AUTO_TOKEN_GAS = 250_000;
    /// @dev Wait, in seconds, before a payout wallet or payout account whose automatic payment failed is tried
    /// again.
    uint48 private constant AUTO_PAY_COOLDOWN = 1 hours;
    /// @dev Initial target for wallet or social payouts.
    uint8 internal constant TARGET_WALLETS = 0;
    /// @dev Permanent destination after conversion to holder rewards.
    uint8 internal constant TARGET_HOLDERS = 3;
    /// @dev Reward stream that holds the social identity escrow. Stream 0 is the main holder reward stream.
    uint8 private constant ESCROW_STREAM = 1;
    /// @dev Half the secp256k1 curve order. Signatures with a larger `s` are rejected as malleable.
    uint256 private constant SECP256K1_HALF_N = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;
    /// @dev Type tag of the social identity claim message signed by the verifier.
    bytes32 private constant CLAIM_TYPEHASH = keccak256(
        "SocialClaim(uint256 chainId,address module,bytes32 identityHash,address payoutAccount,uint256 verificationNonce,uint64 validUntil)"
    );

    /// @notice Payout instructions encoded as a single tuple in LaunchConfig.moduleConfig.
    /// @dev The factory reads the fixed fields before the clone decodes the arrays. Social payouts and wallet
    /// payouts are mutually exclusive.
    struct Config {
        /// @notice Share of creator fees assigned to wallets or a social identity, in basis points.
        uint16 payoutBps;
        /// @notice Share of creator fees assigned to holders. Together with payoutBps this must total 10,000.
        uint16 rewardBps;
        /// @notice Hash of the social identity to verify, or zero for a market without social payouts.
        bytes32 identityHash;
        /// @notice Up to five distinct payout wallets. Empty for social and holder-only payouts.
        address[] recipients;
        /// @notice Wallet shares of the payout portion in recipient order. Must total 10,000 when wallets are
        /// configured.
        uint16[] shares;
    }

    /// @notice How incoming fees are split, as stored after launch.
    /// @dev The two lane shares are fixed at launch. `creatorTarget` and `hasRewardToken` change at most once,
    /// through `giveCreatorShareToHolders`.
    struct LaneConfig {
        /// @notice Portion of creator fees assigned to the creator target, in basis points.
        uint16 payoutBps;
        /// @notice Portion of creator fees assigned directly to holders, in basis points.
        uint16 rewardBps;
        /// @notice Whether the token supports active holder accounting, including social escrow.
        bool hasRewardToken;
        /// @notice Destination of the creator portion. Zero selects the initial configuration and 3 permanently
        /// selects holders.
        uint8 creatorTarget;
    }

    /// @notice State of the social identity payout lane.
    struct SocialState {
        /// @notice Identity bound to the launch and the verification digest.
        bytes32 identityHash;
        /// @notice Last Unix second for the first verification. Later account changes use a new signature.
        uint64 claimDeadline;
        /// @notice Earliest Unix second for another automatic creator payout attempt.
        uint48 retryAfter;
        /// @notice Most recently verified wallet, or zero before the first successful claim.
        address payoutAccount;
        /// @notice Claim sequence number included in the signed digest and incremented on success.
        uint256 verificationNonce;
    }

    /// @notice Unpaid liabilities in raw quote units.
    /// @dev `escrowTotal` is already included in `holder`. Adding it again would understate the amount available
    /// for allocation.
    struct Reserves {
        /// @notice Unpaid holder distributions across both streams, including failed holder payments.
        uint256 holder;
        /// @notice Outstanding credits to payout wallets, including former recipients.
        uint256 payout;
        /// @notice Ordinary rewards awaiting distribution to eligible supply.
        uint256 rewardWaiting;
        /// @notice Portion of holder allocated to social escrow and subject to the first verification.
        uint256 escrowTotal;
        /// @notice Social escrow awaiting distribution to eligible supply.
        uint256 escrowWaiting;
        /// @notice Unpaid quote owed to the verified social account.
        uint256 creatorOwed;
    }

    /// @dev Holders found in one bounded scan of the holder list, with what each is owed.
    struct HolderRound {
        /// @notice Candidate wallets selected for this batch.
        address[] accounts;
        /// @notice Payable quote amounts in the same order as accounts.
        uint256[] owed;
        /// @notice Number of populated entries in accounts and owed.
        uint256 found;
        /// @notice Number of holder entries examined, including those below the payout threshold.
        uint256 scanned;
        /// @notice Next holder index to examine on this stream.
        uint256 cursor;
    }

    /// @notice The singleton market registry and event emitter.
    KraktMarket public immutable marketCore;
    /// @notice The `KraktHook`. The only caller of `work`.
    address public immutable hook;
    /// @notice The `KraktFeeVault` that sends creator fees to this module.
    address public immutable feeLedger;
    /// @notice The Uniswap v4 adapter that holds the market's launch position.
    KraktLiquidity public immutable adapter;
    /// @dev The adapter's Uniswap v4 pool manager, read once at deployment. `autoPay` checks its open debts.
    address private immutable _poolManager;
    /// @notice Time, in seconds after launch, within which a social identity must verify its first payout account.
    uint64 public immutable claimWindow;
    /// @notice Contract whose owner may change the verifier on the implementation.
    Ownable public immutable governor;
    /// @dev Signer of social identity claims. Read from the implementation. A clone's own copy is unused.
    address private _verifier;
    /// @notice Manager of the wallet payout lane. Zero for a social identity lane, no payout lane, or after
    /// renouncing.
    address public manager;
    /// @notice How incoming fees are split.
    LaneConfig public laneConfig;
    /// @notice State of the social identity payout lane.
    SocialState public social;
    /// @notice Quote amounts held for each purpose.
    Reserves public reserves;
    /// @dev The first batch to attempt on the next call. Zero selects wallets or the social account and one selects
    /// holders.
    uint8 private _nextLane;
    /// @dev Index of the payout wallet the payout lane looks at first on its next call. Each call pays one wallet
    /// at most, so a trade never carries several wallet payments.
    uint8 private _walletCursor;
    /// @dev Alternate ordinary and expired escrow distributions so both streams can make progress.
    bool private _payEscrowNext;
    /// @dev Set on the implementation by the constructor and on a clone by `initialize`.
    bool private _initialized;
    /// @notice Quote owed to each payout wallet, in quote base units.
    mapping(address account => uint256 amount) public payoutOwed;
    /// @notice Share of each current payout wallet, in basis points of the payout lane.
    mapping(address account => uint16 shareBps) public payoutShare;
    /// @notice Unix time, in seconds, before which a failed automatic payment to a payout wallet is not retried.
    mapping(address account => uint48 time) public payoutRetryAfter;
    /// @notice Holder payouts that failed automatically, per account and asset, claimable. The asset is always the
    /// quote.
    mapping(address account => mapping(address asset => uint256 amount)) public assetOwed;
    /// @dev Current payout wallets, in configuration order.
    address[] private _recipients;
    /// @dev Next holder-list index each reward stream scans.
    mapping(uint8 stream => uint256 cursor) private _holderCursor;
    /// @dev Holder-list entries scanned in a row on each stream with nothing payable. A round that finds a payable
    /// holder resets it, and so do `HOLDER_ROUND_RESTART` minimums of new rewards on the stream (see
    /// `_freshRewards`). See `_streamIdle`.
    mapping(uint8 stream => uint256 scans) private _quietScans;
    /// @dev Rewards distributed on each stream since its scan was last restarted, in quote base units. A stream
    /// whose whole holder list was scanned with nothing payable stays idle until this reaches
    /// `HOLDER_ROUND_RESTART` times `minPayout`. A holder below the minimum until then claims by hand.
    mapping(uint8 stream => uint256 amount) private _freshRewards;

    /// @notice The verifier that signs social identity claims changed. Emitted by the implementation only.
    /// @param previous The verifier replaced.
    /// @param next The new verifier.
    event VerifierUpdated(address indexed previous, address indexed next);

    /// @notice `initialize` is called a second time, or on the implementation.
    error AlreadyInitialized();
    /// @notice A configuration, address or recipient list is not valid, and when `claimCreator` is called on a
    /// market with no social identity lane.
    error InvalidModuleConfig();
    /// @notice A hook-only function is called by another account.
    error NotHook();
    /// @notice The market record does not name this module, or does not match the settings in the clone's code.
    error NotMarket();
    /// @notice The caller is not the current payout manager.
    error NotManager();
    /// @notice The manager changes the payout wallets or gives the lane to holders less than 24 hours after launch.
    error StrategyLocked();
    /// @notice A claim finds nothing owed to the caller, and when `payCreator` is called before a payout account is
    /// verified.
    error NothingToClaim();
    /// @notice A transfer or approval fails.
    error TransferFailed();
    /// @notice A claim signature is malformed, malleable, or not from the verifier.
    error InvalidSignature();
    /// @notice A claim signature is past its `validUntil` time.
    error VerificationExpired();
    /// @notice A first social identity claim comes after the claim deadline.
    /// @param deadline The claim deadline, as Unix time in seconds.
    error ClaimWindowClosed(uint64 deadline);
    /// @notice `setVerifier` is called on a market's clone, or by an account that is not the owner of `governor`.
    error Unauthorized();

    /// @dev Restricts a function to the hook.
    modifier onlyHook() {
        if (msg.sender != hook) revert NotHook();
        _;
    }

    /// @notice Deploys the implementation that every market's module clones.
    /// @dev Marks the implementation initialized so it can never be set up as a market's module. Reverts with
    /// `InvalidModuleConfig` if any argument is zero.
    /// @param marketCore_ The singleton market registry.
    /// @param hook_ The `KraktHook`.
    /// @param feeLedger_ The `KraktFeeVault`.
    /// @param adapter_ The Uniswap v4 adapter.
    /// @param verifier_ Initial signer of social identity claims.
    /// @param claimWindow_ Social identity claim window, in seconds.
    /// @param governor_ Contract whose owner may change the verifier.
    constructor(
        KraktMarket marketCore_,
        address hook_,
        address feeLedger_,
        KraktLiquidity adapter_,
        address verifier_,
        uint64 claimWindow_,
        Ownable governor_
    ) {
        if (
            address(marketCore_) == address(0) || hook_ == address(0) || feeLedger_ == address(0)
                || address(adapter_) == address(0) || verifier_ == address(0) || claimWindow_ == 0 || address(governor_) == address(0)
        ) revert InvalidModuleConfig();
        marketCore = marketCore_;
        hook = hook_;
        feeLedger = feeLedger_;
        adapter = adapter_;
        _poolManager = address(adapter_.poolManager());
        _verifier = verifier_;
        claimWindow = claimWindow_;
        governor = governor_;
        _initialized = true;
    }

    /// @notice Initializes a market's payout split and optional social claim window.
    /// @dev The clone checks its immutable arguments against the registered market before accepting the
    /// configuration. Initialization is single-use and disabled on the implementation.
    /// @param config ABI-encoded `Config`.
    function initialize(bytes calldata config) external {
        if (_initialized) revert AlreadyInitialized();
        _initialized = true;
        address market_ = market();
        address creator_ = creator();
        Types.Market memory record = marketCore.market(market_);
        if (
            record.token != market_ || record.module != address(this) || record.creator != creator_ || record.quote != quote()
                || record.startCap != startCap() || record.launchTimestamp != launchedAt()
        ) revert NotMarket();

        Config memory cfg = abi.decode(config, (Config));
        if (uint256(cfg.payoutBps) + cfg.rewardBps != Types.BPS) revert InvalidModuleConfig();

        bool hasSocial = cfg.identityHash != bytes32(0);
        uint64 deadline;
        if (cfg.payoutBps == 0) {
            if (hasSocial || cfg.recipients.length != 0 || cfg.shares.length != 0) revert InvalidModuleConfig();
        } else if (hasSocial) {
            if (cfg.recipients.length != 0 || cfg.shares.length != 0) revert InvalidModuleConfig();
            deadline = uint64(block.timestamp) + claimWindow;
            social.identityHash = cfg.identityHash;
            social.claimDeadline = deadline;
        } else {
            manager = creator_;
            _setRecipients(cfg.recipients, cfg.shares);
        }

        laneConfig = LaneConfig({
            payoutBps: cfg.payoutBps,
            rewardBps: cfg.rewardBps,
            hasRewardToken: cfg.rewardBps != 0 || hasSocial,
            creatorTarget: TARGET_WALLETS
        });

        marketCore.emitMarketConfigured(
            market_, manager, cfg.payoutBps, cfg.rewardBps, TARGET_WALLETS, cfg.recipients, cfg.shares, cfg.identityHash, deadline
        );
    }

    /// @notice The market token, which is also the reward token when the launch uses holder rewards.
    /// @dev Read from the clone's code. Zero on the implementation.
    /// @return The market token.
    function market() public view returns (address) {
        return address(uint160(_arg(0)));
    }

    /// @notice The account that launched the market.
    /// @dev Read from the clone's code. Zero on the implementation.
    /// @return The creator.
    function creator() public view returns (address) {
        return address(uint160(_arg(1)));
    }

    /// @notice The market's quote. Zero means native ETH.
    /// @dev Read from the clone's code. Zero on the implementation.
    /// @return The quote.
    function quote() public view returns (address) {
        return address(uint160(_arg(2)));
    }

    /// @notice Returns the launch cap in raw quote units before tick rounding.
    /// @return The start cap, in quote base units.
    function startCap() public view returns (uint256) {
        return _arg(3);
    }

    /// @notice Smallest automatic payment to a holder or recipient, in quote base units. Smaller amounts wait and
    /// stay claimable.
    /// @dev Read from the clone's code. Zero on the implementation.
    /// @return The payout minimum, in quote base units.
    function minPayout() public view returns (uint256) {
        return _arg(4);
    }

    /// @notice Launch time of the market, as Unix time in seconds. The manager's lane changes are allowed 24 hours
    /// after it.
    /// @dev Read from the clone's code. Zero on the implementation.
    /// @return The launch time, as Unix time in seconds.
    function launchedAt() public view returns (uint64) {
        return uint64(_arg(5));
    }

    /// @notice The signer whose signature verifies a social identity payout account.
    /// @dev A market's clone reads the verifier from its implementation, so one `setVerifier` call there covers
    /// every market.
    /// @return The verifier address.
    function verifier() public view returns (address) {
        return market() == address(0) ? _verifier : KraktRewards(payable(_implementation())).verifier();
    }

    /// @notice Rotates the signer used by all clones of this implementation.
    /// @dev Only the governor's owner may call the implementation directly. Clones resolve the current signer at
    /// verification time.
    /// @param next The new verifier. Must not be zero.
    function setVerifier(address next) external {
        if (market() != address(0) || msg.sender != governor.owner()) revert Unauthorized();
        if (next == address(0)) revert InvalidModuleConfig();
        emit VerifierUpdated(_verifier, next);
        _verifier = next;
    }

    /// @notice Accounts for newly received quote funds.
    /// @dev The actual balance above reserves determines income. The arguments are ignored. During a claim or
    /// management change the outer call performs accounting after the flush.
    function onProjectFeeReceived(address, uint256) external {
        if (_reentrancyGuardEntered()) return;
        _accountFeesGuarded();
    }

    /// @dev `_accountFees` under the reentrancy guard, for the unguarded fee callback.
    function _accountFeesGuarded() private nonReentrant {
        _accountFees();
    }

    /// @notice Hands the manager role to `next`.
    /// @dev Only the manager. Reverts if `next` is zero or the market token.
    /// @param next The new manager.
    function setManager(address next) external {
        if (msg.sender != manager) revert NotManager();
        _setManager(next);
    }

    /// @notice Permanently ends management without changing the payout split.
    /// @dev The current manager may renounce immediately. No successor can be appointed afterward.
    function renounceManager() external {
        if (msg.sender != manager) revert NotManager();
        _endManagement(market());
    }

    /// @notice Replaces the payout wallets and their shares for future fees.
    /// @dev Only the manager may redirect fees, beginning 24 hours after launch. Pending fees settle under the old
    /// split and prior credits remain claimable.
    /// @param recipients One to five distinct, nonzero payout wallets.
    /// @param shares Positive wallet shares in basis points, in recipient order, totaling 10,000.
    function setRecipients(address[] calldata recipients, uint16[] calldata shares) external nonReentrant {
        _settleForManager();
        _setRecipients(recipients, shares);
        marketCore.emitCreatorTargetChanged(market(), TARGET_WALLETS, recipients, shares);
    }

    /// @notice Permanently redirects the creator portion to holders and ends management.
    /// @dev Only the manager may call after the 24-hour delay. Prior credits remain claimable. Rewards activate
    /// once if the market started with wallet payouts only.
    function giveCreatorShareToHolders() external nonReentrant {
        _settleForManager();
        address market_ = market();
        if (!RewardBase(market_).rewardsOn()) RewardBase(market_).activateRewards();
        laneConfig.creatorTarget = TARGET_HOLDERS;
        laneConfig.hasRewardToken = true;
        _clearRecipients();
        marketCore.emitCreatorTargetChanged(market_, TARGET_HOLDERS, new address[](0), new uint16[](0));

        _endManagement(market_);
    }

    /// @dev Clear the sole authority that can appoint a successor or change wallet allocations.
    function _endManagement(address market_) private {
        manager = address(0);
        marketCore.emitManagerChanged(market_, msg.sender, address(0));
    }

    /// @dev Require a successful flush under the current split before redirecting future fees.
    function _settleForManager() private {
        if (msg.sender != manager) revert NotManager();
        if (block.timestamp < launchedAt() + REDIRECT_DELAY) revert StrategyLocked();
        _flushAndAccount(true);
    }

    /// @notice Returns the final EIP-191 digest for a social payout account.
    /// @dev The digest binds the chain, module, identity, wallet, nonce and expiry. It already includes the
    /// Ethereum signed-message prefix.
    /// @param account The payout account being verified.
    /// @param validUntil Last Unix time, in seconds, at which the signature is accepted.
    /// @return The digest to sign.
    function verificationDigest(address account, uint64 validUntil) public view returns (bytes32) {
        bytes32 hash = keccak256(
            abi.encode(CLAIM_TYPEHASH, block.chainid, address(this), social.identityHash, account, social.verificationNonce, validUntil)
        );
        return keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", hash));
    }

    /// @notice Verifies the caller as the payout account for a social identity.
    /// @dev The first successful claim moves escrow to the creator balance and must arrive by the claim deadline. A
    /// later signature may rotate the account. Each success consumes one nonce. Payment is separate.
    /// @param validUntil Last Unix time, in seconds, at which the signature is accepted.
    /// @param signature 65-byte verifier signature over `verificationDigest(msg.sender, validUntil)`.
    function claimCreator(uint64 validUntil, bytes calldata signature) external nonReentrant {
        SocialState storage s = social;
        if (s.identityHash == bytes32(0)) revert InvalidModuleConfig();
        if (s.payoutAccount == address(0) && block.timestamp > s.claimDeadline) revert ClaimWindowClosed(s.claimDeadline);
        if (block.timestamp > validUntil) revert VerificationExpired();
        if (_recover(verificationDigest(msg.sender, validUntil), signature) != verifier()) revert InvalidSignature();
        _flushAndAccount(false);
        ++s.verificationNonce;
        if (s.payoutAccount == address(0)) {
            uint256 esc = reserves.escrowTotal;
            reserves.creatorOwed += esc + reserves.escrowWaiting;
            // Move the escrow liability out of the holder reserve exactly once on first verification.
            reserves.holder -= esc;
            reserves.escrowTotal = 0;
            reserves.escrowWaiting = 0;
        }
        s.payoutAccount = msg.sender;
        s.retryAfter = 0;
        address market_ = market();
        marketCore.emitPayoutAccountVerified(market_, msg.sender, s.verificationNonce);

        IHookWake(hook).wakeModule(market_);
    }

    /// @notice Pays the verified social identity payout account everything it is owed, with no minimum.
    /// @dev Anyone may call. The payment always goes to the payout account. Pending creator fees are flushed and
    /// accounted first. Reverts if no payout account is verified yet, or if the transfer fails. Does nothing when
    /// nothing is owed.
    function payCreator() external nonReentrant {
        if (social.payoutAccount == address(0)) revert NothingToClaim();
        _flushAndAccount(false);
        _paySocialCreator();
    }

    /// @notice Withdraws the caller's outstanding quote credits to a chosen recipient.
    /// @dev Attempts to collect pending fees first. Includes holder rewards, wallet credits, verified creator
    /// balances and failed quote payments. Escrow becomes claimable by holders only after an unclaimed deadline.
    /// @param to Receiver of the payment.
    /// @return quotePaid Quote sent, in quote base units.
    function claimAll(address to) external nonReentrant returns (uint256 quotePaid) {
        if (to == address(0)) revert InvalidModuleConfig();
        _flushAndAccount(false);

        address caller = msg.sender;
        address quote_ = quote();
        address market_ = market();
        LaneConfig memory lc = laneConfig;
        SocialState storage s = social;

        if (lc.hasRewardToken) {
            quotePaid += _claimStream(0, caller);
            if (s.identityHash != bytes32(0) && s.payoutAccount == address(0) && block.timestamp > s.claimDeadline) {
                quotePaid += _claimStream(ESCROW_STREAM, caller);
            }
        }

        uint256 pOwed = payoutOwed[caller];
        if (pOwed != 0) {
            payoutOwed[caller] = 0;
            reserves.payout -= pOwed;
            quotePaid += pOwed;
            marketCore.emitPayoutPaid(market_, caller, to, pOwed);
        }

        if (s.identityHash != bytes32(0) && caller == s.payoutAccount && reserves.creatorOwed != 0) {
            uint256 cOwed = reserves.creatorOwed;
            reserves.creatorOwed = 0;
            quotePaid += cOwed;
            marketCore.emitCreatorPaid(market_, caller, cOwed);
        }

        uint256 failedQuote = assetOwed[caller][quote_];
        if (failedQuote != 0) {
            assetOwed[caller][quote_] = 0;
            reserves.holder -= failedQuote;
            quotePaid += failedQuote;
        }

        if (quotePaid == 0) revert NothingToClaim();
        _send(quote_, to, quotePaid);
    }

    /// @notice Pays the caller, to `to`, the failed automatic holder payouts they are owed in one asset.
    /// @dev Anyone may call for themselves. Unlike `claimAll`, it does not flush the fee ledger. Reverts if `to` is
    /// zero, nothing is owed in `asset`, or the transfer fails.
    /// @param asset The quote (zero for native ETH).
    /// @param to Receiver of the payment.
    /// @return amount Amount of `asset` sent, in its base units.
    function claimAsset(address asset, address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0)) revert InvalidModuleConfig();
        amount = assetOwed[msg.sender][asset];
        if (amount == 0) revert NothingToClaim();
        assetOwed[msg.sender][asset] = 0;
        reserves.holder -= amount;
        _send(asset, to, amount);
    }

    /// @notice Checks whether fees, waiting distributions or eligible balances may require a payout job.
    /// @return True when `work` may make progress.
    function hasReadyWork() external view returns (bool) {
        Reserves storage r = reserves;
        if (_unaccounted() != 0) return true;
        if (r.escrowWaiting != 0 || r.rewardWaiting != 0) return true;
        LaneConfig memory lc = laneConfig;
        SocialState storage s = social;
        uint256 minP = minPayout();
        if (s.identityHash != bytes32(0)) {
            if (s.payoutAccount != address(0)) {
                if (r.creatorOwed >= minP && block.timestamp >= s.retryAfter) return true;
            } else if (block.timestamp > s.claimDeadline && lc.hasRewardToken) {
                if (r.holder >= minP && ((r.escrowTotal != 0 && !_streamIdle(ESCROW_STREAM)) || !_streamIdle(0))) return true;
            }
        } else if (r.payout >= minP) {
            uint256 count = _recipients.length;
            for (uint256 i; i < count; ++i) {
                address acc = _recipients[i];
                if (payoutOwed[acc] > minP && block.timestamp >= payoutRetryAfter[acc]) return true;
            }
        }
        return lc.hasRewardToken && _mainHolderReserve() >= minP && !_streamIdle(0);
    }

    /// @notice Accounts for new fees and advances one automatic payout batch.
    /// @dev Only the hook may call. Wallet and holder batches alternate priority. During a nested callback, report
    /// pending work so the hook can retry after the current payment finishes.
    /// @return more True when more work may remain, so the hook keeps the module marked busy.
    function work() external onlyHook returns (bool more) {
        if (_reentrancyGuardEntered()) return true;
        return _work();
    }

    /// @dev `work` under the reentrancy guard.
    function _work() private nonReentrant returns (bool) {
        _accountFees();
        uint8 first = _nextLane;
        _nextLane = first ^ 1;
        for (uint8 i; i < 2; ++i) {
            uint8 lane = first ^ i;
            if (lane == 0 && _payRecipientLane()) return true;
            if (lane == 1 && _payRewards()) return true;
        }
        return false;
    }

    /// @notice Number of current payout wallets.
    /// @return The number of wallets.
    function recipientCount() external view returns (uint256) {
        return _recipients.length;
    }

    /// @notice Payout wallet at `index`, in configuration order.
    /// @dev Reverts when `index` is not below `recipientCount()`.
    /// @param index Position in the wallet list, from zero.
    /// @return The wallet address.
    function recipientAt(uint256 index) external view returns (address) {
        return _recipients[index];
    }

    /// @dev Claims can proceed from existing reserves if redemption fails. A split change requires a successful
    /// flush so pending income cannot move to new recipients.
    function _flushAndAccount(bool strict) private {
        address market_ = market();
        if (strict) IFeeLedgerFlush(feeLedger).flushProjectFees(market_);
        else try IFeeLedgerFlush(feeLedger).flushProjectFees(market_) {} catch {}
        _accountFees();
    }

    /// @dev Split only the balance above existing liabilities. Round the holder portion down and assign the
    /// remainder to the payout destination. Retry waiting distributions even when no new fees have arrived.
    function _accountFees() private {
        Reserves storage r = reserves;
        LaneConfig memory lc = laneConfig;
        SocialState storage s = social;
        uint256 incoming = _unaccounted();

        if (incoming == 0) {
            if (lc.hasRewardToken) {
                if (s.identityHash != bytes32(0) && s.payoutAccount == address(0) && r.escrowWaiting != 0) {
                    uint256 w = r.escrowWaiting;
                    if (block.timestamp > s.claimDeadline) {
                        r.escrowWaiting = 0;
                        _shareRewards(w);
                        return;
                    } else if (_shareWithHolders(ESCROW_STREAM, w)) {
                        r.escrowTotal += w;
                        r.escrowWaiting = 0;
                    }
                }
                _shareRewards(0);
            }
            return;
        }

        uint256 reward = incoming * lc.rewardBps / Types.BPS;
        uint256 payout = incoming - reward;

        if (lc.payoutBps == 0) {
            reward = incoming;
            payout = 0;
        }

        if (payout != 0) {
            if (s.identityHash != bytes32(0)) {
                if (s.payoutAccount != address(0)) {
                    r.creatorOwed += payout;
                } else if (block.timestamp <= s.claimDeadline) {
                    uint256 totalEscrow = r.escrowWaiting + payout;
                    if (_shareWithHolders(ESCROW_STREAM, totalEscrow)) {
                        r.escrowTotal += totalEscrow;
                        r.escrowWaiting = 0;
                        marketCore.emitFeesHeld(market(), payout, s.claimDeadline);
                    } else {
                        r.escrowWaiting = totalEscrow;
                    }
                } else {
                    reward += payout;
                }
            } else {
                if (lc.creatorTarget == TARGET_WALLETS) _creditRecipients(payout);
                else reward += payout;
            }
        }

        if (lc.hasRewardToken) {
            if (s.identityHash != bytes32(0) && s.payoutAccount == address(0) && block.timestamp > s.claimDeadline && r.escrowWaiting != 0)
            {
                reward += r.escrowWaiting;
                r.escrowWaiting = 0;
            }
            _shareRewards(reward);
        }
    }

    /// @dev Distributes `reward` plus earlier undistributed rewards on stream 0, or keeps the total waiting if the
    /// token cannot distribute it yet.
    function _shareRewards(uint256 reward) private {
        uint256 amount = reserves.rewardWaiting + reward;
        if (amount == 0) return;
        reserves.rewardWaiting = _shareWithHolders(0, amount) ? 0 : amount;
    }

    /// @dev Distributes `amount` across eligible holders on `stream` and moves it into the holder reserve. The
    /// token refuses, under the conditions listed at `RewardBase.distribute` (for example an eligible supply below
    /// one whole token). The caller then keeps the amount waiting. A distribution resets the stream's quiet-scan
    /// count, since holders now have something to collect.
    function _shareWithHolders(uint8 stream, uint256 amount) private returns (bool shared) {
        if (amount == 0) return false;
        shared = RewardBase(market()).distribute(stream, amount);
        if (shared) {
            reserves.holder += amount;
            uint256 fresh = _freshRewards[stream] + amount;
            if (fresh >= minPayout() * HOLDER_ROUND_RESTART) {
                _quietScans[stream] = 0;

                fresh = 1;
            }
            _freshRewards[stream] = fresh;
        }
    }

    /// @dev Allocate by wallet share and assign any rounding remainder to the final recipient.
    function _creditRecipients(uint256 amount) private {
        uint256 count = _recipients.length;
        uint256 assigned;
        for (uint256 i; i < count; ++i) {
            address account = _recipients[i];
            uint256 share = i + 1 == count ? amount - assigned : amount * payoutShare[account] / Types.BPS;
            payoutOwed[account] += share;
            assigned += share;
        }
        reserves.payout += amount;
    }

    /// @dev Pay the verified social account in full or rotate among eligible wallets. Automatic wallet payments
    /// leave one base unit credited. Failed transfers remain claimable and enter a retry cooldown.
    function _payRecipientLane() private returns (bool) {
        SocialState storage s = social;
        uint256 minimum = minPayout();
        address quote_ = quote();
        address market_ = market();
        if (s.identityHash != bytes32(0)) {
            if (s.payoutAccount == address(0) || reserves.creatorOwed < minimum || block.timestamp < s.retryAfter) return false;

            uint256 amount = reserves.creatorOwed;
            if (_trySend(quote_, s.payoutAccount, amount)) {
                reserves.creatorOwed = 0;
                marketCore.emitCreatorPaid(market_, s.payoutAccount, amount);
                return true;
            }
            s.retryAfter = uint48(block.timestamp) + AUTO_PAY_COOLDOWN;
            marketCore.emitAutoPayFailed(market_, s.payoutAccount, quote_, amount);
            return false;
        }
        uint256 count = _recipients.length;
        uint256 start = _walletCursor;
        for (uint256 i; i < count; ++i) {
            uint256 index = (start + i) % count;
            address account = _recipients[index];
            uint256 owed = payoutOwed[account];

            if (owed <= minimum || block.timestamp < payoutRetryAfter[account]) continue;
            _walletCursor = uint8((index + 1) % count);

            // Keep the wallet credit slot nonzero between automated payments. A direct claim clears it.
            uint256 amount = owed - 1;
            if (_trySend(quote_, account, amount)) {
                payoutOwed[account] = 1;
                reserves.payout -= amount;
                marketCore.emitPayoutPaid(market_, account, account, amount);
            } else {
                payoutRetryAfter[account] = uint48(block.timestamp) + AUTO_PAY_COOLDOWN;
                marketCore.emitAutoPayFailed(market_, account, quote_, amount);
            }
            return true;
        }
        return false;
    }

    /// @dev Pays the social identity payout account its full balance with all remaining gas. Reverts if the
    /// transfer fails.
    function _paySocialCreator() private {
        uint256 amount = reserves.creatorOwed;
        if (amount == 0) return;
        reserves.creatorOwed = 0;
        address to = social.payoutAccount;
        marketCore.emitCreatorPaid(market(), to, amount);
        _send(quote(), to, amount);
    }

    /// @dev Runs one holder reward round. After an unclaimed social identity's deadline, rounds alternate between
    /// stream 0 and the escrow stream, and the lane reports more work while either stream still has holders to
    /// scan.
    function _payRewards() private returns (bool) {
        LaneConfig memory lc = laneConfig;

        if (!lc.hasRewardToken || _mainHolderReserve() < minPayout()) return false;
        SocialState storage s = social;
        if (s.identityHash != bytes32(0) && s.payoutAccount == address(0) && block.timestamp > s.claimDeadline) {
            bool escrowOn = !_streamIdle(ESCROW_STREAM);
            bool mainOn = !_streamIdle(0);
            bool escrowNext = escrowOn && (!mainOn || !_payEscrowNext);
            if (!escrowNext && !mainOn) return false;
            _payEscrowNext = escrowNext;
            bool more = _payHolders(escrowNext ? ESCROW_STREAM : 0);
            return more || (escrowNext ? mainOn : escrowOn);
        }

        return !_streamIdle(0) && _payHolders(0);
    }

    /// @dev Scans part of the holder list from the stream's cursor, records the payouts of holders owed at least
    /// `minPayout`, and pays them in the quote. A failed transfer is kept in `assetOwed` for the holder to claim.
    /// Returns false when the token has no holders, or once a full pass of the list has found nothing to pay.
    function _payHolders(uint8 stream) private returns (bool more) {
        address market_ = market();
        address quote_ = quote();
        RewardBase token = RewardBase(market_);
        uint256 count = token.holderCount();
        if (count == 0) return false;
        HolderRound memory round = _findHolders(stream, count, AUTO_GAS_RESERVE);
        if (round.scanned == 0) return true;
        _holderCursor[stream] = round.cursor;
        uint256 found = round.found;
        if (found == 0) {
            uint256 quiet = _quietScans[stream] + round.scanned;
            _quietScans[stream] = quiet;
            return quiet < count;
        }
        _quietScans[stream] = 0;

        uint256 total;
        for (uint256 i; i < found; ++i) {
            token.recordPayout(stream, round.accounts[i], round.owed[i]);
            total += round.owed[i];
        }
        reserves.holder -= total;

        address[] memory paidAccounts = new address[](found);
        uint256[] memory paidAmounts = new uint256[](found);
        uint256 paidCount;
        for (uint256 i; i < found; ++i) {
            uint256 share = round.owed[i];
            address account = round.accounts[i];
            if (_trySend(quote_, account, share)) {
                paidAccounts[paidCount] = account;
                paidAmounts[paidCount] = share;
                ++paidCount;
            } else {
                assetOwed[account][quote_] += share;
                reserves.holder += share;
                marketCore.emitAutoPayFailed(market_, account, quote_, share);
            }
        }
        if (paidCount != 0) {
            assembly ("memory-safe") {
                mstore(paidAccounts, paidCount)
                mstore(paidAmounts, paidCount)
            }
            marketCore.emitHoldersPaid(market_, quote_, paidAccounts, paidAmounts);
        }
        return true;
    }

    /// @dev Scan from the saved cursor and wrap at the end. Bound both the number of entries inspected and the
    /// number of transfers, reserving enough gas to finish settlement.
    function _findHolders(uint8 stream, uint256 count, uint256 overhead) private view returns (HolderRound memory round) {
        RewardBase token = RewardBase(market());
        bool large = gasleft() >= LARGE_ROUND_GAS;
        uint256 maxFound = large ? AUTO_HOLDERS : TRADE_HOLDERS;
        uint256 maxScan = large ? AUTO_SCAN : TRADE_SCAN;
        if (count < maxScan) maxScan = count;
        round.accounts = new address[](maxFound);
        round.owed = new uint256[](maxFound);
        uint256 minimum = minPayout();
        uint256 cursor = _holderCursor[stream] % count;
        uint256 perHolder = quote() == address(0) ? GAS_PER_NATIVE_HOLDER : GAS_PER_HOLDER;
        uint256 scanned;
        uint256 found;
        for (; scanned < maxScan && found < maxFound && gasleft() > overhead + (found + 1) * perHolder; ++scanned) {
            address account = token.holderAt(cursor);
            cursor = cursor + 1 == count ? 0 : cursor + 1;
            uint256 amount = token.withdrawable(stream, account);
            if (amount == 0 || amount < minimum) continue;
            round.accounts[found] = account;
            round.owed[found] = amount;
            ++found;
        }
        round.found = found;
        round.scanned = scanned;
        round.cursor = cursor;
    }

    /// @dev Records everything `account` can withdraw on `stream` as paid and takes it out of the holder reserve.
    /// The caller sends it.
    function _claimStream(uint8 stream, address account) private returns (uint256 amount) {
        RewardBase token = RewardBase(market());
        amount = token.withdrawable(stream, account);
        if (amount == 0) return 0;
        token.recordPayout(stream, account, amount);
        reserves.holder -= amount;
    }

    /// @dev The part of the holder reserve that holders can be paid from now. While a social identity is unclaimed
    /// and its claim window is open, the escrow distributed on the escrow stream cannot be withdrawn yet, so it is
    /// left out. Otherwise the whole holder reserve.
    function _mainHolderReserve() private view returns (uint256) {
        SocialState storage s = social;
        uint256 held = reserves.holder;
        if (s.identityHash != bytes32(0) && s.payoutAccount == address(0) && block.timestamp <= s.claimDeadline) {
            return held - reserves.escrowTotal;
        }
        return held;
    }

    /// @dev A stream is idle if rewards are inactive, the holder list is empty or a full scan found no payable
    /// balances.
    function _streamIdle(uint8 stream) private view returns (bool) {
        if (!laneConfig.hasRewardToken) return true;
        uint256 count = RewardBase(market()).holderCount();
        return count == 0 || _quietScans[stream] >= count;
    }

    /// @dev Balance available to split after subtracting all outstanding liabilities.
    function _unaccounted() private view returns (uint256) {
        Reserves storage r = reserves;
        // Escrow already assigned to holders is included in r.holder.
        uint256 reserved = r.holder + r.payout + r.rewardWaiting + r.escrowWaiting + r.creatorOwed;
        uint256 bal = _quoteBalance();
        return bal > reserved ? bal - reserved : 0;
    }

    /// @dev Current balance of ETH or the configured ERC-20 quote.
    function _quoteBalance() private view returns (uint256) {
        address quote_ = quote();
        return quote_ == address(0) ? address(this).balance : IERC20(quote_).balanceOf(address(this));
    }

    /// @dev Sets the manager and emits the change through `KraktMarket`. Reverts if `next` is zero or the market
    /// token.
    function _setManager(address next) private {
        address market_ = market();
        if (next == address(0) || next == market_) revert InvalidModuleConfig();
        address prev = manager;
        manager = next;
        marketCore.emitManagerChanged(market_, prev, next);
    }

    /// @dev Replaces the payout wallets. Reverts unless there are 1 to `MAX_RECIPIENTS` distinct non-zero wallets,
    /// each with a non-zero share, and the shares add up to 10,000. Balances already owed to wallets are kept.
    function _setRecipients(address[] memory recipients, uint16[] memory shares) private {
        uint256 count = recipients.length;
        if (count == 0 || count != shares.length || count > MAX_RECIPIENTS) revert InvalidModuleConfig();
        _clearRecipients();
        uint256 total;
        for (uint256 i; i < count; ++i) {
            address account = recipients[i];
            if (account == address(0) || shares[i] == 0 || payoutShare[account] != 0) revert InvalidModuleConfig();
            payoutShare[account] = shares[i];
            _recipients.push(account);
            total += shares[i];
        }
        if (total != Types.BPS) revert InvalidModuleConfig();
    }

    /// @dev Removes every payout wallet and its share. Balances in `payoutOwed` are kept.
    function _clearRecipients() private {
        for (uint256 i; i < _recipients.length; ++i) {
            payoutShare[_recipients[i]] = 0;
        }
        delete _recipients;
    }

    /// @dev Automatic payment with capped gas, so a recipient that reverts or burns gas cannot block the work
    /// round. An ERC-20 payment runs as a separate call (`autoPay`) that is undone when the recipient leaves a debt
    /// open in the pool manager.
    function _trySend(address asset, address to, uint256 amount) private returns (bool ok) {
        if (asset == address(0)) return _rawSend(asset, to, amount, AUTO_NATIVE_GAS);
        try this.autoPay(asset, to, amount) {
            return true;
        } catch {
            return false;
        }
    }

    /// @notice Executes one ERC-20 payout in an isolated call from this module.
    /// @dev Revert the payment if the number of unsettled PoolManager deltas changes. The outer call can then
    /// retain the failed credit for a manual claim.
    /// @param asset The ERC-20 to pay.
    /// @param to The receiver.
    /// @param amount Amount, in the token's base units.
    function autoPay(address asset, address to, uint256 amount) external {
        if (msg.sender != address(this)) revert Unauthorized();
        IExttload pool = IExttload(_poolManager);
        bytes32 openBefore = pool.exttload(NonzeroDeltaCount.NONZERO_DELTA_COUNT_SLOT);
        if (!_rawSend(asset, to, amount, AUTO_TOKEN_GAS) || pool.exttload(NonzeroDeltaCount.NONZERO_DELTA_COUNT_SLOT) != openBefore) {
            revert TransferFailed();
        }
    }

    /// @dev Payment with all remaining gas. Reverts if it fails.
    function _send(address asset, address to, uint256 amount) private {
        if (!_rawSend(asset, to, amount, gasleft())) revert TransferFailed();
    }

    /// @dev Send ETH or call ERC-20 transfer with a gas budget. Accept empty return data only from a contract.
    /// Malformed Boolean data reverts so an ambiguous transfer cannot leave a duplicate credit.
    function _rawSend(address asset, address to, uint256 amount, uint256 gasLimit) private returns (bool ok) {
        if (asset == address(0)) {
            assembly ("memory-safe") {
                ok := call(gasLimit, to, amount, 0, 0, 0, 0)
            }
            return ok;
        }
        bytes memory data;
        (ok, data) = asset.call{gas: gasLimit}(abi.encodeCall(IERC20.transfer, (to, amount)));
        ok = ok && (data.length == 0 ? asset.code.length != 0 : abi.decode(data, (bool)));
    }

    /// @dev Recovers the signer of a 65-byte (r, s, v) signature. Rejects high-`s` (malleable) signatures, a `v`
    /// other than 27 or 28, and a zero result.
    function _recover(bytes32 digest, bytes calldata sig) private pure returns (address signer) {
        if (sig.length != 65) revert InvalidSignature();
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly ("memory-safe") {
            r := calldataload(sig.offset)
            s := calldataload(add(sig.offset, 32))
            v := byte(0, calldataload(add(sig.offset, 64)))
        }
        if (uint256(s) > SECP256K1_HALF_N || (v != 27 && v != 28)) revert InvalidSignature();
        signer = ecrecover(digest, v, r, s);
        if (signer == address(0)) revert InvalidSignature();
    }

    /// @dev The implementation this clone delegates to, read from the clone's code, where the 20-byte address
    /// starts at byte 10.
    function _implementation() private view returns (address implementation) {
        assembly ("memory-safe") {
            extcodecopy(address(), 0, 10, 20)
            implementation := shr(96, mload(0))
        }
    }

    /// @dev Read one immutable word from the clone. The arguments are market, creator, quote, launch cap, payout
    /// minimum and launch timestamp, in that order.
    function _arg(uint256 index) private view returns (uint256 word) {
        if (address(this).code.length != CLONE_SIZE) return 0;
        assembly ("memory-safe") {
            extcodecopy(address(), 0, add(ARGS_OFFSET, shl(5, index)), 0x20)
            word := mload(0)
        }
    }

    /// @notice Accepts native-coin fees and pool manager payments. Any native ETH received counts as fee income on
    /// a native-quote market.
    receive() external payable {}
}
