// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {BaseHook} from "@openzeppelin/uniswap-hooks/base/BaseHook.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {NonzeroDeltaCount} from "@uniswap/v4-core/src/libraries/NonzeroDeltaCount.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {KraktFeeVault} from "../fees/KraktFeeVault.sol";
import {Types} from "../libraries/Types.sol";

/// @title IMsgSender
/// @custom:project Krakt
/// @notice Lets a trusted router report the wallet it is trading for.
/// @dev The hook reads it only from routers the owner has marked in `trustedRouter`.
interface IMsgSender {
    /// @notice The wallet on whose behalf the router is swapping.
    /// @return The wallet address.
    function msgSender() external view returns (address);
}

/// @title IModuleWork
/// @custom:project Krakt
/// @notice The calls the hook makes to a market module to schedule and run the module's automatic work.
/// @dev The hook calls `work` only inside a job, and `hasReadyWork` whenever it decides whether to mark the module
/// busy.
interface IModuleWork {
    /// @notice Runs one bounded step of the module's automatic work.
    /// @return more True when more work may remain.
    function work() external returns (bool more);

    /// @notice Whether `work` has something to do.
    /// @return True when `work` may make progress.
    function hasReadyWork() external view returns (bool);
}

/// @title KraktHook
/// @custom:project Krakt
/// @notice Charges quote-denominated fees on Krakt pools and schedules bounded payout work.
/// @dev The adapter registers the pool before initialization. A registrar fixes its fees and module once. Both
/// trade directions are available immediately after configuration. Fees are held as ERC-6909 claims until the vault
/// requests redemption.
contract KraktHook is BaseHook, Ownable, IUnlockCallback {
    using StateLibrary for IPoolManager;

    /// @notice Protocol release this hook belongs to.
    uint8 public constant PROTOCOL_RELEASE = Types.PROTOCOL_RELEASE;
    /// @notice Gas, in gas units, kept back for the rest of a trade or poke after a job runs.
    uint256 public constant TRADE_GAS_RESERVE = 250_000;
    /// @notice Multiple of a market's job threshold above which off-chain views report its fees as overdue. Not
    /// used on chain.
    uint256 public constant JOB_OVERDUE_MULTIPLE = 10;
    /// @dev Gas given to the module's `social()` view when its work runs out.
    uint256 private constant WAKE_READ_GAS = 20_000;
    /// @notice A job rides only on a trade whose quote volume is at least the market's job threshold divided by
    /// this number, so a small trade never pays for the market's fee work. Anyone can still run a waiting job with
    /// `poke`.
    uint256 public constant JOB_TRADE_DIVISOR = 4;
    /// @dev Set when the payout module has work waiting.
    uint8 private constant FLAG_MODULE_BUSY = 1 << 1;
    /// @dev Set when the market token sorts before the quote asset.
    uint8 private constant FLAG_TOKEN_IS_0 = 1 << 2;
    /// @dev Bit 4 of the flags holds the job step to try first next time (0 or 1). Bit 5 is unused.
    uint8 private constant STEP_SHIFT = 4;
    /// @dev Mask of the job step bits in the flags.
    uint8 private constant STEP_MASK = 0x30;
    /// @dev Unlock action for one requested payout job.
    uint8 private constant UNLOCK_POKE = 0;
    /// @dev Unlock action for redeeming one quote asset.
    uint8 private constant UNLOCK_REDEEM = 1;
    /// @dev Unlock action for redeeming a batch of quote assets.
    uint8 private constant UNLOCK_REDEEM_MANY = 2;
    /// @dev Transient flag shared by nested calls to prevent overlapping payout jobs.
    bytes32 private constant JOB_RUNNING_SLOT = 0x24ed63b0dbebc0a8879f26d6eef6e7c7d18eaad751b5db07af8cd7e5a563175e;

    /// @notice Per-pool state, packed so the swap path reads few slots. Written at registration and configuration.
    /// Afterwards only the flags and the module wake time change.
    struct PoolData {
        /// @notice Token paired with the quote asset. Zero identifies an unregistered pool.
        address token;

        /// @notice Platform rate fixed at launch, in basis points.
        uint16 protocolFeeBps;

        /// @notice Creator rate fixed at launch, in basis points.
        uint16 projectFeeBps;

        /// @notice True after the registrar has finalized the pool. Registration alone does not enable swaps.
        bool configured;

        /// @notice Packed currency order, pending work and scheduler step.
        uint8 flags;
        /// @notice Quote currency, or zero for native ETH.
        address quote;

        /// @notice Unix time in seconds for the next scheduled module check. Zero indicates no scheduled wake.
        uint40 wakeAt;
        /// @notice Liquidity adapter authorized to initialize this pool.
        address adapter;

        /// @notice Reward clone for this market, or zero if it has no creator fee.
        address module;
        /// @notice Pending creator fees needed for automatic redemption, in quote base units.
        uint128 threshold;
    }

    /// @notice The registered identity of a pool, as returned by `poolConfig`.
    struct PoolConfig {
        /// @notice Registered market token.
        address token;
        /// @notice Asset in which fees accrue, or zero for ETH.
        address quote;
        /// @notice Adapter that registered the pool.
        address adapter;
    }

    /// @dev One swap as seen by the hook. Amounts are in base units. Fees and `volume` are in the quote.
    struct Trade {
        /// @notice Pool identifier derived from the full V4 pool key.
        bytes32 marketId;
        /// @notice Market token bought or sold.
        address token;
        /// @notice Currency in which fees are accounted.
        address quote;
        /// @notice Wallet identified by a trusted router, or zero when unavailable.
        address trader;
        /// @notice Reserved event field. The fee vault resolves the direct referrer independently.
        address referrer;
        /// @notice True for quote in and market tokens out.
        bool isBuy;
        /// @notice True when the caller specified the input amount.
        bool exactInput;
        /// @notice Swap input in base units of the input currency.
        uint256 input;
        /// @notice Swap output in base units of the output currency.
        uint256 output;
        /// @notice Gross quote amount used to calculate fees, in quote base units.
        uint256 volume;
        /// @notice Platform portion of the combined fee, rounded down in quote base units.
        uint256 platformFee;
        /// @notice Creator portion including any residual rounding unit.
        uint256 projectFee;
    }

    /// @notice The singleton market registry. Names the launch factories that may configure pools.
    KraktMarket public immutable marketCore;
    /// @notice Gas, in gas units, given to the automatic job that runs inside a trade.
    uint256 public immutable JOB_GAS;
    /// @notice The fee ledger that records every trade's fees. Set once by `configure`.
    KraktFeeVault public feeLedger;
    /// @notice The adapter that registers pools and owns launch liquidity. Set once by `configure`.
    address public adapter;
    /// @notice Routers whose `msgSender()` is taken as the trader, and that must forward enough gas for a waiting
    /// job.
    mapping(address router => bool trusted) public trustedRouter;
    /// @notice Pool id of each market token's official pool. Zero for an unknown token.
    mapping(address token => bytes32 marketId) public marketIdByToken;
    /// @dev State of each official pool, by pool id.
    mapping(bytes32 marketId => PoolData pool) private _pools;

    /// @notice The adapter registered a market token's official pool.
    /// @param token The market token.
    /// @param marketId The pool id, which is also the market id.
    /// @param quote The quote. Zero means native ETH.
    event PoolRegistered(address indexed token, bytes32 indexed marketId, address indexed quote);

    /// @notice The owner trusted or untrusted a router.
    /// @param router The router.
    /// @param trusted True when the router is now trusted.
    event TrustedRouterSet(address indexed router, bool trusted);

    /// @notice A trader bought the market token.
    /// @param token The market token.
    /// @param trader Wallet reported by a trusted router, otherwise the swap sender.
    /// @param referrer Reserved field, always zero. Read ReferralCredited on the vault for actual credits.
    /// @param marketId The pool id.
    /// @param quoteIn Quote paid, including both fees.
    /// @param tokensOut Market tokens received.
    /// @param platformFee Platform fee, in the quote.
    /// @param projectFee Creator fee, in the quote.
    /// @param sqrtPriceX96 Pool sqrt price (Q64.96) after the trade.
    event Buy(
        address indexed token,
        address indexed trader,
        address indexed referrer,
        bytes32 marketId,
        uint256 quoteIn,
        uint256 tokensOut,
        uint256 platformFee,
        uint256 projectFee,
        uint160 sqrtPriceX96
    );

    /// @notice A trader sold the market token.
    /// @param token The market token.
    /// @param trader Wallet reported by a trusted router, otherwise the swap sender.
    /// @param referrer Reserved field, always zero. Read ReferralCredited on the vault for actual credits.
    /// @param marketId The pool id.
    /// @param tokensIn Market tokens sold.
    /// @param quoteOut Quote out of the pool before fees. The trader receives `quoteOut - platformFee -
    /// projectFee`.
    /// @param platformFee Platform fee, in the quote.
    /// @param projectFee Creator fee, in the quote.
    /// @param sqrtPriceX96 Pool sqrt price (Q64.96) after the trade.
    event Sell(
        address indexed token,
        address indexed trader,
        address indexed referrer,
        bytes32 marketId,
        uint256 tokensIn,
        uint256 quoteOut,
        uint256 platformFee,
        uint256 projectFee,
        uint160 sqrtPriceX96
    );

    /// @notice Emitted when the guarded job or module work step reverts.
    /// @param token The market token.
    event JobFailed(address indexed token);

    /// @notice The caller lacks the role required for this operation.
    error Unauthorized();
    /// @notice The job gas budget, wiring or fee configuration is invalid, or the hook is already wired.
    error InvalidConfig();
    /// @notice The pool key does not match the market, registration is duplicated or the pool cannot be configured
    /// for this token.
    error InvalidPool();
    /// @notice The requested swap has a zero amount or the market is missing or unconfigured.
    error UnknownPool();
    /// @notice A trusted swap or explicit payout request has too little gas for pending work and settlement.
    error GasLimitTooLow();
    /// @notice The swap failed its fill requirement or a fee delta exceeded the signed 128-bit range.
    error PartialFill();
    /// @notice A payout job changed the number of unsettled PoolManager deltas. The guarded call rolls the job
    /// back.
    error JobLeftDebt();

    /// @notice Deploys the hook. The deployment reverts unless the hook address encodes the permissions of
    /// `getHookPermissions`.
    /// @param owner_ The owner, who sets the wiring once and chooses the trusted routers.
    /// @param poolManager_ The Uniswap v4 pool manager.
    /// @param marketCore_ The singleton market registry.
    /// @param jobGas_ Gas given to the automatic job inside a trade. Must not be zero.
    constructor(address owner_, IPoolManager poolManager_, KraktMarket marketCore_, uint256 jobGas_) BaseHook(poolManager_) Ownable(owner_) {
        if (jobGas_ == 0) revert InvalidConfig();
        marketCore = marketCore_;
        JOB_GAS = jobGas_;
    }

    /// @notice Returns the initialization and swap callbacks enabled for Krakt pools.
    /// @dev Both swap callbacks may return deltas to charge fees in the quote asset.
    /// @return The hook permissions.
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /// @notice Sets the vault and liquidity adapter once.
    /// @dev Only the owner may configure these addresses. Both must be nonzero.
    /// @param feeLedger_ The fee ledger.
    /// @param adapter_ The Uniswap v4 adapter.
    function configure(KraktFeeVault feeLedger_, address adapter_) external onlyOwner {
        if (address(feeLedger) != address(0) || address(feeLedger_) == address(0) || adapter_ == address(0)) {
            revert InvalidConfig();
        }
        feeLedger = feeLedger_;
        adapter = adapter_;
    }

    /// @notice Updates whether the hook trusts a router to identify traders.
    /// @dev Only the owner may change this setting. When an automatic job is due, a trusted router must leave
    /// sufficient gas for the job and settlement.
    /// @param router The router.
    /// @param trusted True to trust it.
    function setTrustedRouter(address router, bool trusted) external onlyOwner {
        trustedRouter[router] = trusted;
        emit TrustedRouterSet(router, trusted);
    }

    /// @notice Registers a market's official pool before initialization.
    /// @dev Only the configured adapter may register a matching token and quote pair with this hook.
    /// @param token The market token.
    /// @param quote The quote. Zero means native ETH.
    /// @param key The pool key.
    /// @return marketId The pool id, which is also the market id.
    function registerOfficialPool(address token, address quote, PoolKey calldata key) external returns (bytes32 marketId) {
        if (msg.sender != adapter) revert Unauthorized();
        address currency0 = Currency.unwrap(key.currency0);
        address currency1 = Currency.unwrap(key.currency1);
        if (
            token == address(0) || token == quote || address(key.hooks) != address(this) || key.fee != 0
                || !((currency0 == token && currency1 == quote) || (currency1 == token && currency0 == quote))
        ) revert InvalidPool();
        marketId = PoolId.unwrap(PoolIdLibrary.toId(key));
        if (_pools[marketId].token != address(0) || marketIdByToken[token] != bytes32(0)) revert InvalidPool();
        PoolData storage pool = _pools[marketId];
        pool.token = token;
        pool.quote = quote;
        pool.adapter = msg.sender;
        if (currency0 == token) pool.flags = FLAG_TOKEN_IS_0;
        marketIdByToken[token] = marketId;
        emit PoolRegistered(token, marketId, quote);
    }

    /// @notice Sets the fee rates, reward module and payout threshold once for a registered pool.
    /// @dev The caller must be a registrar. The hook enforces independent caps of 1% for the platform and 3% for
    /// the creator. The threshold is clamped to a nonzero uint128.
    /// @param token The market token.
    /// @param marketId The pool id.
    /// @param module The market module, or zero for none.
    /// @param protocolFeeBps Platform fee, in basis points of trade volume.
    /// @param projectFeeBps Creator fee, in basis points of trade volume.
    /// @param threshold Pending creator fees, in quote base units, at which the job pays the module.
    function configurePool(
        address token,
        bytes32 marketId,
        address module,
        uint16 protocolFeeBps,
        uint16 projectFeeBps,
        uint256 threshold
    ) external {
        if (!marketCore.isRegistrar(msg.sender)) revert Unauthorized();
        PoolData storage pool = _pools[marketId];
        if (pool.token != token || pool.configured) revert InvalidPool();
        // Every registrar must respect the same 1% platform and 3% creator ceilings.
        if (protocolFeeBps > Types.MAX_PLATFORM_FEE_BPS || projectFeeBps > Types.MAX_PROJECT_FEE_BPS) revert InvalidConfig();
        pool.protocolFeeBps = protocolFeeBps;
        pool.projectFeeBps = projectFeeBps;
        pool.configured = true;
        if (module != address(0)) pool.module = module;
        pool.threshold = _amount128(threshold);
    }

    /// @notice Checks whether a module has work pending and marks it for a future job.
    /// @dev Anyone may request a check. Missing or already busy modules and failed readiness checks leave the flags
    /// unchanged.
    /// @param token The market token.
    function wakeModule(address token) public {
        PoolData storage pool = _pools[marketIdByToken[token]];
        address mod = pool.module;
        if (mod == address(0) || (pool.flags & FLAG_MODULE_BUSY) != 0) return;
        try IModuleWork(mod).hasReadyWork() returns (bool ready) {
            if (ready) pool.flags |= FLAG_MODULE_BUSY;
            else _scheduleWake(pool, mod);
        } catch {}
    }

    /// @notice The registered token, quote and adapter of a pool. All zero for an unknown pool.
    /// @param marketId The pool id.
    /// @return The pool's registered identity.
    function poolConfig(bytes32 marketId) external view returns (PoolConfig memory) {
        PoolData storage pool = _pools[marketId];
        return PoolConfig(pool.token, pool.quote, pool.adapter);
    }

    /// @notice Whether `token`'s module has automatic work waiting.
    /// @param token The market token.
    /// @return True when the module is marked busy.
    function moduleBusy(address token) external view returns (bool) {
        return (_pools[marketIdByToken[token]].flags & FLAG_MODULE_BUSY) != 0;
    }

    /// @notice Where `token`'s creator fees go, as read by the fee ledger.
    /// @param token The market token.
    /// @return quote The market's quote. Zero means native ETH.
    /// @return module The market module, or zero for none.
    function projectFeeDestination(address token) external view returns (address quote, address module) {
        PoolData storage pool = _pools[marketIdByToken[token]];
        return (pool.quote, pool.module);
    }

    /// @notice Runs a payout job outside a swap for a registered market.
    /// @dev Opens a PoolManager unlock, checks readiness and reserves gas for settlement. Reverts if work is
    /// waiting and the supplied gas is insufficient.
    /// @param token The market token.
    /// @return worked True when a job step made progress.
    function poke(address token) external returns (bool worked) {
        if (marketIdByToken[token] == bytes32(0)) revert UnknownPool();
        bytes memory result = poolManager.unlock(abi.encode(UNLOCK_POKE, abi.encode(token)));
        worked = abi.decode(result, (bool));
    }

    /// @notice Turns `amount` of the hook's fee claims in `quote` into tokens sent to `to`.
    /// @dev Only the fee ledger, while the pool manager is unlocked (inside a job).
    /// @param quote The quote. Zero means native ETH.
    /// @param amount Amount, in quote base units.
    /// @param to Receiver.
    function redeem(address quote, uint256 amount, address to) external {
        if (msg.sender != address(feeLedger)) revert Unauthorized();
        _redeem(quote, amount, to);
    }

    /// @notice Opens a PoolManager unlock and redeems one quote asset.
    /// @dev Only the vault may call. PoolManager must be locked on entry.
    /// @param quote The quote. Zero means native ETH.
    /// @param amount Amount, in quote base units.
    /// @param to Receiver.
    function redeemUnlocking(address quote, uint256 amount, address to) external {
        if (msg.sender != address(feeLedger)) revert Unauthorized();
        poolManager.unlock(abi.encode(UNLOCK_REDEEM, abi.encode(quote, amount, to)));
    }

    /// @notice Redeems several quotes to one receiver in a single unlock. Zero amounts are skipped.
    /// @dev Only the fee ledger. `amounts` must be at least as long as `quotes`. Reverts while the pool manager is
    /// already unlocked.
    /// @param quotes The quotes. Zero means native ETH.
    /// @param amounts Amount of each quote, in its base units.
    /// @param to Receiver.
    function redeemManyUnlocking(address[] calldata quotes, uint256[] calldata amounts, address to) external {
        if (msg.sender != address(feeLedger)) revert Unauthorized();
        poolManager.unlock(abi.encode(UNLOCK_REDEEM_MANY, abi.encode(quotes, amounts, to)));
    }

    /// @notice Pool manager callback for `poke` and the redeem functions.
    /// @dev Only the pool manager. For a poke, returns the ABI-encoded `worked` flag.
    /// @param data ABI-encoded action and its payload.
    /// @return The encoded result.
    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        (uint8 action, bytes memory payload) = abi.decode(data, (uint8, bytes));
        if (action == UNLOCK_REDEEM) {
            (address quote, uint256 amount, address to) = abi.decode(payload, (address, uint256, address));
            _redeem(quote, amount, to);
            return "";
        }
        if (action == UNLOCK_REDEEM_MANY) {
            (address[] memory quotes, uint256[] memory amounts, address to) = abi.decode(payload, (address[], uint256[], address));
            for (uint256 i; i < quotes.length; ++i) {
                if (amounts[i] != 0) _redeem(quotes[i], amounts[i], to);
            }
            return "";
        }
        address token = abi.decode(payload, (address));
        bytes32 marketId = marketIdByToken[token];

        wakeModule(token);
        uint256 gas_ = gasleft();

        if (gas_ < JOB_GAS + TRADE_GAS_RESERVE && _jobWaiting(token, marketId)) revert GasLimitTooLow();
        return abi.encode(gas_ > TRADE_GAS_RESERVE && _runJobGuarded(token, marketId, gas_ - TRADE_GAS_RESERVE));
    }

    /// @notice Executes one fee transfer or one module work step.
    /// @dev Only the hook can enter through its guarded self-call. Rotate the first step for fairness and reject a
    /// change in the number of unsettled PoolManager deltas.
    /// @param token The market token.
    /// @param marketId The pool id.
    /// @return worked True when a step made progress.
    function runJob(address token, bytes32 marketId) external returns (bool worked) {
        if (msg.sender != address(this)) revert Unauthorized();
        _setJobRunning(true);

        bytes32 openBefore = poolManager.exttload(NonzeroDeltaCount.NONZERO_DELTA_COUNT_SLOT);
        PoolData storage pool = _pools[marketId];
        uint8 flags = pool.flags;
        uint8 first = ((flags & STEP_MASK) >> STEP_SHIFT) & 1;
        pool.flags = (flags & ~STEP_MASK) | ((first ^ 1) << STEP_SHIFT);

        for (uint8 i; i < 2 && !worked; ++i) {
            uint8 step = first ^ i;
            if (step == 0) {
                address mod = pool.module;
                bool paid;

                if (mod != address(0)) {
                    try feeLedger.payModule(token, pool.quote, mod, pool.threshold) returns (bool ok) {
                        paid = ok;
                    } catch {}
                }
                if (paid) {
                    worked = true;
                    try IModuleWork(mod).hasReadyWork() returns (bool ready) {
                        if (ready) pool.flags |= FLAG_MODULE_BUSY;
                        else _scheduleWake(pool, mod);
                    } catch {
                        pool.flags |= FLAG_MODULE_BUSY;
                    }
                }
            } else {
                if ((pool.flags & FLAG_MODULE_BUSY) != 0) {
                    address mod = pool.module;
                    try IModuleWork(mod).work() returns (bool more) {
                        if (!more) {
                            pool.flags &= ~FLAG_MODULE_BUSY;
                            _scheduleWake(pool, mod);
                        }
                    } catch {
                        pool.flags &= ~FLAG_MODULE_BUSY;
                        _scheduleWake(pool, mod);
                        emit JobFailed(token);
                    }
                    worked = true;
                }
            }
        }
        // A job runs inside a swap unlock. It must leave the count of unsettled currencies unchanged.
        if (poolManager.exttload(NonzeroDeltaCount.NONZERO_DELTA_COUNT_SLOT) != openBefore) revert JobLeftDebt();
        _setJobRunning(false);
    }

    /// @dev Only the adapter may initialize a pool, and only a registered one, so no pool with this hook exists
    /// outside the registry. Reverts with `Unauthorized` otherwise.
    function _beforeInitialize(address sender, PoolKey calldata key, uint160) internal view override returns (bytes4) {
        PoolData storage pool = _pools[PoolId.unwrap(PoolIdLibrary.toId(key))];
        if (pool.token == address(0) || sender != pool.adapter) revert Unauthorized();
        return this.beforeInitialize.selector;
    }

    /// @dev For an exact-input buy or exact-output sell, the specified amount is in quote units. Take the fee here
    /// so the pool sees the net buy input or the gross sell output. The other two swap forms settle their fee after
    /// the pool computes the quote delta.
    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        bytes32 marketId = PoolId.unwrap(PoolIdLibrary.toId(key));
        PoolData storage pool = _pools[marketId];
        address token = pool.token;

        if (token == address(0) || !pool.configured || params.amountSpecified == 0) revert UnknownPool();

        uint8 flags = pool.flags;
        bool exactInput = params.amountSpecified < 0;
        bool isBuy = params.zeroForOne != ((flags & FLAG_TOKEN_IS_0) != 0);
        uint256 specified = exactInput ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);

        BeforeSwapDelta delta = BeforeSwapDeltaLibrary.ZERO_DELTA;
        // Only exact-input buys and exact-output sells specify the quote amount before the swap.
        if (isBuy == exactInput) {
            uint256 bps = uint256(pool.protocolFeeBps) + pool.projectFeeBps;
            uint256 fee = exactInput ? _feeWithin(specified, bps) : _feeOnTop(specified, bps);
            if (fee != 0) {
                poolManager.mint(address(this), Currency.wrap(pool.quote).toId(), fee);
                delta = toBeforeSwapDelta(_toInt128(fee), 0);
            }
        }
        return (this.beforeSwap.selector, delta, 0);
    }

    /// @dev Validate the fill and settle any remaining quote fee. Record credits before attempting automatic work.
    /// A trusted router must supply the job budget when work is due. Other callers may defer it.
    function _afterSwap(address sender, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        Trade memory trade = _readSwap(key, params, delta);
        PoolData storage pool = _pools[trade.marketId];
        int128 afterDelta;
        // For the other two swap forms the quote amount is known only after the pool computes its delta.
        if (trade.isBuy != trade.exactInput) {
            uint256 totalFee = trade.platformFee + trade.projectFee;
            if (totalFee != 0) {
                poolManager.mint(address(this), Currency.wrap(trade.quote).toId(), totalFee);
                afterDelta = _toInt128(totalFee);
            }
        }

        trade.trader = _readTrader(sender);
        uint256 threshold = pool.threshold;
        bool ledgerWaiting =
            feeLedger.record(trade.token, trade.quote, trade.trader, trade.referrer, trade.platformFee, trade.projectFee, threshold);

        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(PoolId.wrap(trade.marketId));
        address reported = trade.trader != address(0) ? trade.trader : sender;
        if (trade.isBuy) {
            emit Buy(
                trade.token,
                reported,
                trade.referrer,
                trade.marketId,
                trade.volume,
                trade.output,
                trade.platformFee,
                trade.projectFee,
                sqrtPriceX96
            );
        } else {
            emit Sell(
                trade.token,
                reported,
                trade.referrer,
                trade.marketId,
                trade.input,
                trade.volume,
                trade.platformFee,
                trade.projectFee,
                sqrtPriceX96
            );
        }

        uint40 wake = pool.wakeAt;
        if (wake != 0 && block.timestamp >= wake) {
            pool.wakeAt = 0;
            pool.flags |= FLAG_MODULE_BUSY;
        }
        bool waiting = ledgerWaiting || (pool.flags & FLAG_MODULE_BUSY) != 0;

        if (waiting && trade.volume >= threshold / JOB_TRADE_DIVISOR && !_jobRunning()) {
            if (gasleft() >= JOB_GAS + TRADE_GAS_RESERVE) {
                _runJobGuarded(trade.token, trade.marketId, JOB_GAS);
            } else if (trustedRouter[sender]) {
                revert GasLimitTooLow();
            }
        }
        return (this.afterSwap.selector, afterDelta);
    }

    /// @dev Reconstruct gross quote volume and check the specified amount. A partial exact-input sell can pass this
    /// hook with liquidity remaining, but the Krakt router still requires a full fill. Round the combined fee up
    /// and the platform share down.
    function _readSwap(PoolKey calldata key, SwapParams calldata params, BalanceDelta delta) private view returns (Trade memory trade) {
        trade.marketId = PoolId.unwrap(PoolIdLibrary.toId(key));
        PoolData storage pool = _pools[trade.marketId];
        trade.token = pool.token;
        trade.quote = pool.quote;
        trade.isBuy = params.zeroForOne != ((pool.flags & FLAG_TOKEN_IS_0) != 0);
        trade.exactInput = params.amountSpecified < 0;
        trade.input = uint256(uint128(-(params.zeroForOne ? delta.amount0() : delta.amount1())));
        trade.output = uint256(uint128(params.zeroForOne ? delta.amount1() : delta.amount0()));
        uint256 specified = trade.exactInput ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);
        uint256 protocolBps = pool.protocolFeeBps;
        uint256 bps = protocolBps + pool.projectFeeBps;

        uint256 totalFee;
        if (trade.isBuy) {
            if (trade.exactInput) {
                trade.volume = specified;
                totalFee = _feeWithin(specified, bps);
                if (trade.input != specified - totalFee) revert PartialFill();
            } else {
                if (trade.output != specified) revert PartialFill();
                totalFee = _feeOnTop(trade.input, bps);
                trade.volume = trade.input + totalFee;
            }
        } else if (trade.exactInput) {
            if (trade.input == 0 || (trade.input != specified && poolManager.getLiquidity(PoolId.wrap(trade.marketId)) == 0)) {
                revert PartialFill();
            }
            trade.volume = trade.output;
            totalFee = _feeWithin(trade.output, bps);
        } else {
            totalFee = _feeOnTop(specified, bps);
            trade.volume = specified + totalFee;
            if (trade.output != trade.volume) revert PartialFill();
        }
        if (totalFee != 0) {
            trade.platformFee = totalFee * protocolBps / bps;
            trade.projectFee = totalFee - trade.platformFee;
        }
    }

    /// @dev Compute the fee included in a gross quote amount, rounding up.
    function _feeWithin(uint256 gross, uint256 bps) private pure returns (uint256) {
        return (gross * bps + Types.BPS - 1) / Types.BPS;
    }

    /// @dev Gross up a net amount so that the fee is charged on the full quote volume. The combined fee caps keep
    /// the denominator positive.
    function _feeOnTop(uint256 net, uint256 bps) private pure returns (uint256) {
        uint256 rest = Types.BPS - bps;
        return (net * Types.BPS + rest - 1) / rest - net;
    }

    /// @dev Casts a quote amount to the int128 a hook delta carries. Reverts with `PartialFill` on an amount no
    /// pool can hold.
    function _toInt128(uint256 amount) private pure returns (int128) {
        if (amount > uint128(type(int128).max)) revert PartialFill();
        return int128(uint128(amount));
    }

    /// @dev Clamp the threshold to the nonzero uint128 range.
    function _amount128(uint256 amount) private pure returns (uint128) {
        if (amount == 0) return 1;
        return amount > type(uint128).max ? type(uint128).max : uint128(amount);
    }

    /// @dev Isolate the job in a gas-limited self-call. If the call reverts, rotate the step and clear the busy
    /// flag so a failing module is not retried on every trade.
    function _runJobGuarded(address token, bytes32 marketId, uint256 jobGas) private returns (bool worked) {
        try this.runJob{gas: jobGas}(token, marketId) returns (bool didWork) {
            worked = didWork;
        } catch {
            _setJobRunning(false);
            PoolData storage pool = _pools[marketId];
            uint8 flags = pool.flags;
            uint8 nextStep = (((flags & STEP_MASK) >> STEP_SHIFT) & 1) ^ 1;
            pool.flags = (flags & ~STEP_MASK & ~FLAG_MODULE_BUSY) | (nextStep << STEP_SHIFT);
            emit JobFailed(token);
        }
    }

    /// @dev True when the module is busy or the fee ledger holds creator fees at the market's threshold. False for
    /// a pool that is not configured yet.
    function _jobWaiting(address token, bytes32 marketId) private view returns (bool) {
        PoolData storage pool = _pools[marketId];
        if (pool.threshold == 0) return false;
        return (pool.flags & FLAG_MODULE_BUSY) != 0 || feeLedger.hasWork(token, pool.quote, pool.threshold);
    }

    /// @dev Schedule another readiness check after an unclaimed social deadline. Expiry can make escrow payable
    /// without any new fees arriving.
    function _scheduleWake(PoolData storage pool, address mod) private {
        (bool ok, bytes memory data) = mod.staticcall{gas: WAKE_READ_GAS}(abi.encodeWithSignature("social()"));
        if (!ok || data.length < 160) return;

        (bytes32 identityHash, uint256 deadline,, uint256 payoutAccount,) = abi.decode(data, (bytes32, uint256, uint256, uint256, uint256));
        if (identityHash != bytes32(0) && payoutAccount == 0 && block.timestamp <= deadline && deadline < type(uint40).max) {
            pool.wakeAt = uint40(deadline + 1);
        }
    }

    /// @dev Burns the hook's ERC-6909 claim and takes the underlying from the pool manager to `to`. Needs an open
    /// unlock.
    function _redeem(address quote, uint256 amount, address to) private {
        Currency currency = Currency.wrap(quote);
        poolManager.burn(address(this), currency.toId(), amount);
        poolManager.take(currency, to, amount);
    }

    /// @dev Only a trusted router can identify the wallet. Failure leaves the trader unknown. The vault resolves
    /// referrals from its registry independently of swap data.
    function _readTrader(address sender) private view returns (address trader) {
        if (trustedRouter[sender]) {
            try IMsgSender(sender).msgSender() returns (address wallet) {
                trader = wallet;
            } catch {}
        }
    }

    /// @dev Reads the transient job flag at `JOB_RUNNING_SLOT`.
    function _jobRunning() private view returns (bool running) {
        assembly ("memory-safe") {
            running := tload(JOB_RUNNING_SLOT)
        }
    }

    /// @dev Writes the transient job flag at `JOB_RUNNING_SLOT`.
    function _setJobRunning(bool running) private {
        assembly ("memory-safe") {
            tstore(JOB_RUNNING_SLOT, running)
        }
    }
}
