// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Types} from "../libraries/Types.sol";

/// @title KraktMarket
/// @custom:project Krakt
/// @notice Stores immutable launch records and publishes market lifecycle events for indexers.
/// @dev A registrar can register each token once. Only the registered module may publish its reward and management
/// events here.
contract KraktMarket is Ownable {
    /// @notice Protocol release number, for indexers and SDKs.
    uint8 public constant PROTOCOL_RELEASE = Types.PROTOCOL_RELEASE;
    /// @notice Whether a launch factory may register new markets.
    mapping(address registrar => bool allowed) public isRegistrar;
    /// @dev Market record by token. A zero `token` field means no market is registered.
    mapping(address token => Types.Market market) private _markets;
    /// @dev Every market's token, in registration order.
    address[] private _allTokens;
    /// @dev Each creator's market tokens, in registration order.
    mapping(address creator => address[] tokens) private _tokensByCreator;

    /// @notice A market was registered at launch.
    /// @param token The market's token.
    /// @param quote The quote token, or address zero for native ETH.
    /// @param creator The market's creator.
    /// @param marketId The market's Uniswap v4 pool id.
    /// @param adapter The adapter that holds the market's liquidity.
    /// @param module The market's fee module, or zero for none.
    /// @param protocolFeeBps Platform fee, in basis points (1/10,000).
    /// @param projectFeeBps Creator fee, in basis points (1/10,000).
    /// @param typeId Token type id in `KraktRegistry`.
    /// @param startingMarketCapUsd Declared launch cap in 18-decimal USD. The quote cap determines the opening
    /// price.
    /// @param startCap The starting market cap in quote base units.
    event MarketRegistered(
        address indexed token,
        address indexed quote,
        address indexed creator,
        bytes32 marketId,
        address adapter,
        address module,
        uint16 protocolFeeBps,
        uint16 projectFeeBps,
        bytes32 typeId,
        uint256 startingMarketCapUsd,
        uint256 startCap
    );

    /// @notice A market's fee module configuration, emitted once when the module is initialized at launch.
    /// @dev The two shares, `payoutBps` and `rewardBps`, split the creator fee and sum to 10,000.
    /// @param token The market's token.
    /// @param module The fee module that emitted the event.
    /// @param manager The payout manager. Zero for a social identity payout or no payout.
    /// @param payoutBps Share of the creator fee paid to payout wallets or the social identity, in basis points
    /// (1/10,000).
    /// @param rewardBps Share of the creator fee paid to holders, in basis points.
    /// @param creatorTarget Where the payout share goes, as the module's target code (0 = payout wallets at
    /// launch).
    /// @param recipients Payout wallets. Empty for a social identity payout or no payout.
    /// @param shares Each recipient's share of the payout, in basis points.
    /// @param identityHash Social identity hash. Zero when there is no social identity payout.
    /// @param claimDeadline Unix time, in seconds, until which social identity fees stay escrowed for the handle
    /// owner. Zero without a social identity.
    event MarketConfigured(
        address indexed token,
        address indexed module,
        address manager,
        uint16 payoutBps,
        uint16 rewardBps,
        uint8 creatorTarget,
        address[] recipients,
        uint16[] shares,
        bytes32 identityHash,
        uint64 claimDeadline
    );

    /// @notice A market's fee module paid a batch of holders in one round.
    /// @param token The market's token.
    /// @param asset Market quote asset, with address zero denoting native ETH.
    /// @param accounts Holders paid.
    /// @param amounts Amount paid to each account, in `asset` units.
    event HoldersPaid(address indexed token, address indexed asset, address[] accounts, uint256[] amounts);

    /// @notice A payout wallet recipient's payout was paid.
    /// @param token The market's token.
    /// @param recipient The recipient whose payout was paid.
    /// @param to The address that received the funds.
    /// @param amount Amount paid, in the market's quote token.
    event PayoutPaid(address indexed token, address indexed recipient, address indexed to, uint256 amount);

    /// @notice A market's payout manager changed.
    /// @param token The market's token.
    /// @param previous The previous manager.
    /// @param next The new manager. Zero when the manager renounced.
    event ManagerChanged(address indexed token, address indexed previous, address indexed next);

    /// @notice A market's payout share was redirected or its payout wallets replaced.
    /// @param token The market's token.
    /// @param target The module's target code for the payout share.
    /// @param recipients Payout wallets. Empty unless the target is payout wallets.
    /// @param shares Each recipient's share of the payout, in basis points (1/10,000).
    event CreatorTargetChanged(address indexed token, uint8 target, address[] recipients, uint16[] shares);

    /// @notice A social identity owner verified their payout wallet.
    /// @param token The market's token.
    /// @param payoutAccount The verified payout wallet.
    /// @param verificationNonce The verification nonce the signature used.
    event PayoutAccountVerified(address indexed token, address indexed payoutAccount, uint256 verificationNonce);

    /// @notice A social identity owner was paid.
    /// @param token The market's token.
    /// @param payoutAccount The payout wallet paid.
    /// @param amount Amount paid, in the market's quote token.
    event CreatorPaid(address indexed token, address indexed payoutAccount, uint256 amount);

    /// @notice Social identity fees were escrowed on reward stream 1 until `deadline`.
    /// @param token The market's token.
    /// @param amount This round's payout share added to the escrow, in the market's quote token.
    /// @param deadline Unix time, in seconds, at which the escrow claim window closes.
    event FeesHeld(address indexed token, uint256 amount, uint64 deadline);

    /// @notice An automatic fee module payment failed. The amount stays claimable by `account`.
    /// @param token The market's token.
    /// @param account The account whose payment failed.
    /// @param asset Asset still owed, with address zero denoting native ETH.
    /// @param amount Amount that stays claimable, in `asset` units.
    event AutoPayFailed(address indexed token, address indexed account, address indexed asset, uint256 amount);

    /// @notice A launch factory was allowed or stopped from registering new markets.
    /// @param registrar The launch factory.
    /// @param allowed True when the factory may register new markets.
    event RegistrarSet(address indexed registrar, bool allowed);

    /// @notice `register` is called by an account that is not an allowed launch factory.
    error NotRegistrar();
    /// @notice The caller is not the market's registered fee module, or the market has no module.
    error NotModule();
    /// @notice A market record is missing a required field, or when a registrar address is zero or, when being
    /// allowed, has no code.
    error InvalidMarket();
    /// @notice A market is already registered for the token.
    error AlreadyRegistered();

    /// @notice Creates the core with `registrar_` as its first launch factory.
    /// @param owner_ The owner, who chooses the launch factories.
    /// @param registrar_ The first launch factory. Must be a contract.
    constructor(address owner_, address registrar_) Ownable(owner_) {
        _setRegistrar(registrar_, true);
    }

    /// @notice Allows or stops a launch factory registering new markets. Owner only.
    /// @dev Reverts with `InvalidMarket` on address zero, or when allowing an address with no code.
    /// @param registrar The launch factory.
    /// @param allowed True to allow new registrations, false to stop them.
    function setRegistrar(address registrar, bool allowed) external onlyOwner {
        _setRegistrar(registrar, allowed);
    }

    /// @notice Stores a new market. Allowed launch factories only.
    /// @dev Reverts with `InvalidMarket` when the token, creator, adapter, market id, type id, launch time or start
    /// cap is zero, and with `AlreadyRegistered` for a known token.
    /// @param market_ The full market record.
    function register(Types.Market calldata market_) external {
        if (!isRegistrar[msg.sender]) revert NotRegistrar();
        if (
            market_.token == address(0) || market_.creator == address(0) || market_.adapter == address(0) || market_.marketId == bytes32(0)
                || market_.typeId == bytes32(0) || market_.startCap == 0 || market_.launchTimestamp == 0
        ) revert InvalidMarket();
        if (_markets[market_.token].token != address(0)) revert AlreadyRegistered();

        _markets[market_.token] = market_;
        _allTokens.push(market_.token);
        _tokensByCreator[market_.creator].push(market_.token);
        emit MarketRegistered(
            market_.token,
            market_.quote,
            market_.creator,
            market_.marketId,
            market_.adapter,
            market_.module,
            market_.protocolFeeBps,
            market_.projectFeeBps,
            market_.typeId,
            market_.startingMarketCapUsd,
            market_.startCap
        );
    }

    /// @notice Emits `MarketConfigured` for `token`. The market's fee module only.
    /// @dev The event's `module` field is the caller.
    /// @param token The market's token.
    /// @param manager The payout manager, or zero.
    /// @param payoutBps Payout share of the creator fee, in basis points (1/10,000).
    /// @param rewardBps Holder rewards share of the creator fee, in basis points.
    /// @param creatorTarget The module's target code for the payout share.
    /// @param recipients Payout wallets.
    /// @param shares Each recipient's share of the payout, in basis points.
    /// @param identityHash Social identity hash, or zero.
    /// @param claimDeadline Unix time, in seconds, at which the social identity claim window closes, or zero.
    function emitMarketConfigured(
        address token,
        address manager,
        uint16 payoutBps,
        uint16 rewardBps,
        uint8 creatorTarget,
        address[] calldata recipients,
        uint16[] calldata shares,
        bytes32 identityHash,
        uint64 claimDeadline
    ) external {
        _onlyModule(token);
        emit MarketConfigured(
            token, msg.sender, manager, payoutBps, rewardBps, creatorTarget, recipients, shares, identityHash, claimDeadline
        );
    }

    /// @notice Emits `HoldersPaid` for `token`. The market's fee module only.
    /// @param token The market's token.
    /// @param asset Market quote asset, with address zero denoting native ETH.
    /// @param accounts Holders paid.
    /// @param amounts Amount paid to each holder, in `asset` units.
    function emitHoldersPaid(address token, address asset, address[] calldata accounts, uint256[] calldata amounts) external {
        _onlyModule(token);
        emit HoldersPaid(token, asset, accounts, amounts);
    }

    /// @notice Emits `PayoutPaid` for `token`. The market's fee module only.
    /// @param token The market's token.
    /// @param recipient The payout wallet recipient whose payout was paid.
    /// @param to The address that received the funds.
    /// @param amount Amount paid, in the market's quote token.
    function emitPayoutPaid(address token, address recipient, address to, uint256 amount) external {
        _onlyModule(token);
        emit PayoutPaid(token, recipient, to, amount);
    }

    /// @notice Emits `ManagerChanged` for `token`. The market's fee module only.
    /// @param token The market's token.
    /// @param previous The previous manager.
    /// @param next The new manager, or zero when renounced.
    function emitManagerChanged(address token, address previous, address next) external {
        _onlyModule(token);
        emit ManagerChanged(token, previous, next);
    }

    /// @notice Emits `CreatorTargetChanged` for `token`. The market's fee module only.
    /// @param token The market's token.
    /// @param target The module's target code for the payout share.
    /// @param recipients Payout wallets. Empty unless the target is payout wallets.
    /// @param shares Each recipient's share of the payout, in basis points (1/10,000).
    function emitCreatorTargetChanged(address token, uint8 target, address[] calldata recipients, uint16[] calldata shares) external {
        _onlyModule(token);
        emit CreatorTargetChanged(token, target, recipients, shares);
    }

    /// @notice Emits `PayoutAccountVerified` for `token`. The market's fee module only.
    /// @param token The market's token.
    /// @param payoutAccount The verified social identity payout wallet.
    /// @param verificationNonce The verification nonce the signature used.
    function emitPayoutAccountVerified(address token, address payoutAccount, uint256 verificationNonce) external {
        _onlyModule(token);
        emit PayoutAccountVerified(token, payoutAccount, verificationNonce);
    }

    /// @notice Emits `CreatorPaid` for `token`. The market's fee module only.
    /// @param token The market's token.
    /// @param payoutAccount The social identity payout wallet paid.
    /// @param amount Amount paid, in the market's quote token.
    function emitCreatorPaid(address token, address payoutAccount, uint256 amount) external {
        _onlyModule(token);
        emit CreatorPaid(token, payoutAccount, amount);
    }

    /// @notice Emits `FeesHeld` for `token`. The market's fee module only.
    /// @param token The market's token.
    /// @param amount Amount added to the escrow, in the market's quote token.
    /// @param deadline Unix time, in seconds, at which the escrow claim window closes.
    function emitFeesHeld(address token, uint256 amount, uint64 deadline) external {
        _onlyModule(token);
        emit FeesHeld(token, amount, deadline);
    }

    /// @notice Emits `AutoPayFailed` for `token`. The market's fee module only.
    /// @param token The market's token.
    /// @param account The account whose payment failed.
    /// @param asset Asset still owed, with address zero denoting native ETH.
    /// @param amount Amount that stays claimable, in `asset` units.
    function emitAutoPayFailed(address token, address account, address asset, uint256 amount) external {
        _onlyModule(token);
        emit AutoPayFailed(token, account, asset, amount);
    }

    /// @notice The full market record for `token`.
    /// @param token The market's token.
    /// @return The market record. A zero `token` field means no market was registered for it.
    function market(address token) external view returns (Types.Market memory) {
        return _markets[token];
    }

    /// @notice The fields a router needs to trade `token`, read in one call.
    /// @dev Returns all zeros, with a zero `launchTimestamp`, for an unknown token or address zero. A registered
    /// market always has a non-zero `launchTimestamp`.
    /// @param token The market's token.
    /// @return quote The quote token, or address zero for native ETH.
    /// @return adapter The market's adapter.
    /// @return protocolFeeBps Platform fee, in basis points (1/10,000).
    /// @return projectFeeBps Creator fee, in basis points.
    /// @return launchTimestamp Launch time, as Unix time in seconds.
    function tradeInfo(address token)
        external
        view
        returns (address quote, address adapter, uint16 protocolFeeBps, uint16 projectFeeBps, uint64 launchTimestamp)
    {
        Types.Market storage m = _markets[token];
        if (m.token != token || token == address(0)) return (address(0), address(0), 0, 0, 0);
        return (m.quote, m.adapter, m.protocolFeeBps, m.projectFeeBps, m.launchTimestamp);
    }

    /// @notice Number of markets registered across all factories.
    /// @return The number of markets.
    function marketCount() external view returns (uint256) {
        return _allTokens.length;
    }

    /// @notice Token at `index` in registration order.
    /// @dev Reverts when `index` is not below `marketCount()`.
    /// @param index Position in the list, from zero.
    /// @return The market's token.
    function marketAt(uint256 index) external view returns (address) {
        return _allTokens[index];
    }

    /// @notice Number of markets registered with `creator` as creator.
    /// @param creator The creator.
    /// @return The number of markets.
    function creatorMarketCount(address creator) external view returns (uint256) {
        return _tokensByCreator[creator].length;
    }

    /// @notice Token at `index` in the list of markets registered with `creator` as creator, in registration order.
    /// @dev Reverts when `index` is not below `creatorMarketCount(creator)`.
    /// @param creator The creator.
    /// @param index Position in the list, from zero.
    /// @return The market's token.
    function creatorMarketAt(address creator, uint256 index) external view returns (address) {
        return _tokensByCreator[creator][index];
    }

    /// @dev Reverts with `NotModule` unless the caller is the fee module registered for `token`.
    function _onlyModule(address token) private view {
        address mod = _markets[token].module;
        if (mod == address(0) || msg.sender != mod) revert NotModule();
    }

    /// @dev Shared by the constructor and `setRegistrar`. An address being allowed must have code.
    function _setRegistrar(address registrar, bool allowed) private {
        if (registrar == address(0) || (allowed && registrar.code.length == 0)) revert InvalidMarket();
        isRegistrar[registrar] = allowed;
        emit RegistrarSet(registrar, allowed);
    }
}
