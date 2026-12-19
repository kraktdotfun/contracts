// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IQuoteValuation
/// @custom:project Krakt
/// @notice Converts a USD amount into quote units. Each call returns 0 when no usable price exists.
/// @dev Implemented by `PoolDiscoveryValuation`. USD amounts use 18 decimals. Quote amounts are in the quote
/// token's base units.
interface IQuoteValuation {
    /// @notice The quote amount worth `usdValue`, from the default routes.
    /// @param quote The quote token, or zero for native ETH.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return quoteAmount The quote amount, or 0 when unpriced.
    function amountForUsd(address quote, uint256 usdValue) external view returns (uint256 quoteAmount);

    /// @notice The quote amount worth `usdValue` along an explicit route.
    /// @param quote The quote token, or zero for native ETH.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @param route The ABI-encoded route, or empty for the default routes.
    /// @return quoteAmount The quote amount, or 0 when the route is unusable.
    function amountForUsdVia(address quote, uint256 usdValue, bytes calldata route) external view returns (uint256 quoteAmount);

    /// @notice The default-route valuation with where it came from and whether it meets the depth and liquidity
    /// floors.
    /// @param quote The quote token, or zero for native ETH.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return quoteAmount The quote amount, or 0 when unpriced.
    /// @return source Where the price came from, as `PoolDiscoveryValuation.Source`.
    /// @return depthUsd The route's depth at 1% price impact, in USD with 18 decimals.
    /// @return qualified Whether every leg of the route meets the floors without a fallback rate.
    function priceInfoDetailed(address quote, uint256 usdValue)
        external
        view
        returns (uint256 quoteAmount, uint8 source, uint256 depthUsd, bool qualified);

    /// @notice Converts USD using the configured reference rate without consulting pool prices.
    /// @param quote The quote token, or zero for native ETH.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return The quote amount, or 0 for a quote with no fallback rate.
    function referenceAmount(address quote, uint256 usdValue) external view returns (uint256);
}

/// @title LaunchCurve
/// @custom:project Krakt
/// @notice Validates the declared USD market cap and resolves the quote amount used to price a launch.
/// @dev USD uses 18 decimals. A 32-byte route supplies a direct cap in raw quote units, checked independently of
/// the USD declaration. Other routes use the valuation contract. The opening tick rounds the price to a usable
/// boundary.
contract LaunchCurve {
    /// @notice Minimum declared launch cap of $2,000 with 18 decimals.
    uint256 public constant MIN_STARTING_MARKET_CAP_USD = 2_000 ether;
    /// @notice Maximum declared launch cap of $50,000 with 18 decimals.
    uint256 public constant MAX_STARTING_MARKET_CAP_USD = 50_000 ether;
    /// @notice Lowest direct start cap a creator may supply, in the quote token's base units.
    uint256 public constant MIN_DIRECT_START_CAP = 1_000;
    /// @notice Highest direct start cap a creator may supply, in the quote token's base units.
    uint256 public constant MAX_DIRECT_START_CAP = type(uint112).max;
    /// @notice A launch's USD minimums are converted at its own start cap, but never at less than the valuation's
    /// reference amount for the same USD market cap divided by this.
    uint256 public constant REFERENCE_FLOOR_DIVISOR = 10;
    /// @notice The contract that prices USD amounts in quote tokens.
    IQuoteValuation public immutable valuation;

    /// @notice The starting market cap is not allowed, a direct start cap is out of bounds, no start cap in quote
    /// can be worked out, or the valuation address has no code at deployment.
    error InvalidStartingMarketCap();

    /// @notice Binds the valuation contract used for routed pricing and payout references.
    /// @param valuation_ The valuation contract. Must have code.
    constructor(address valuation_) {
        if (valuation_.code.length == 0) revert InvalidStartingMarketCap();
        valuation = IQuoteValuation(valuation_);
    }

    /// @notice Whether a launch may start at this market cap.
    /// @param startingMarketCapUsd Declared launch cap in 18-decimal USD. The quote cap determines the opening
    /// price.
    /// @return True when it is from `MIN_STARTING_MARKET_CAP_USD` to `MAX_STARTING_MARKET_CAP_USD`, both included.
    function isAllowed(uint256 startingMarketCapUsd) public pure returns (bool) {
        return startingMarketCapUsd >= MIN_STARTING_MARKET_CAP_USD && startingMarketCapUsd <= MAX_STARTING_MARKET_CAP_USD;
    }

    /// @notice The start cap of a launch priced through the default routes.
    /// @dev Reverts `InvalidStartingMarketCap` when the starting market cap is outside the allowed range or the
    /// quote cannot be priced.
    /// @param startingMarketCapUsd Declared launch cap in 18-decimal USD. The quote cap determines the opening
    /// price.
    /// @param quote The quote token, or zero for native ETH.
    /// @return startCap The starting market cap, in the quote token's base units.
    /// @return usd Declared USD cap with 18 decimals, returned unchanged.
    function startCapForLaunch(uint256 startingMarketCapUsd, address quote) external view returns (uint256 startCap, uint256 usd) {
        if (!isAllowed(startingMarketCapUsd)) revert InvalidStartingMarketCap();
        return _startCap(startingMarketCapUsd, quote, "");
    }

    /// @notice The start cap of a launch from a direct amount or a creator-supplied route, or from the default
    /// routes.
    /// @dev See `_startCap` for how `route` is used. Reverts `InvalidStartingMarketCap` when the starting market
    /// cap is outside the allowed range, a direct start cap is out of bounds, or no start cap can be worked out. A
    /// revert of the valuation on a creator-supplied route is passed on unchanged.
    /// @param startingMarketCapUsd Declared launch cap in 18-decimal USD. The quote cap determines the opening
    /// price.
    /// @param quote The quote token, or zero for native ETH.
    /// @param route Empty for the default routes, a 32-byte direct start cap in quote base units, or an ABI-encoded
    /// valuation route.
    /// @return startCap The starting market cap, in the quote token's base units.
    /// @return usd Declared USD cap with 18 decimals, returned unchanged.
    function startCapForLaunchVia(uint256 startingMarketCapUsd, address quote, bytes calldata route)
        external
        view
        returns (uint256 startCap, uint256 usd)
    {
        if (!isAllowed(startingMarketCapUsd)) revert InvalidStartingMarketCap();
        return _startCap(startingMarketCapUsd, quote, route);
    }

    /// @notice Computes the quote basis for automatic payout minimums.
    /// @dev Use the larger of the launch cap and one tenth of the reference amount. An unavailable reference leaves
    /// the cap unchanged. This floor does not alter the launch price.
    /// @param startingMarketCapUsd Declared launch cap in 18-decimal USD. The quote cap determines the opening
    /// price.
    /// @param quote The quote token, or zero for native ETH.
    /// @param startCap The launch's start cap, in the quote token's base units.
    /// @return basis The quote amount worth `usd` when converting USD minimums, in the quote token's base units.
    /// @return usd Declared USD cap with 18 decimals, returned unchanged.
    function minimumsBasis(uint256 startingMarketCapUsd, address quote, uint256 startCap)
        external
        view
        returns (uint256 basis, uint256 usd)
    {
        usd = startingMarketCapUsd;
        basis = startCap;
        try valuation.referenceAmount(quote, usd) returns (uint256 referenceQuote) {
            uint256 floor = referenceQuote / REFERENCE_FLOOR_DIVISOR;
            if (floor > basis) basis = floor;
        } catch {}
    }

    /// @dev Accept a bounded direct amount without consulting a pool. Otherwise prefer a qualified, nonzero default
    /// quote. An explicit fallback route may raise an unqualified default but cannot lower it.
    /// @param startingMarketCapUsd Declared launch cap in 18-decimal USD. The quote cap determines the opening
    /// price.
    /// @param quote The quote token, or zero for native ETH.
    /// @param route Empty, a 32-byte direct start cap, or an ABI-encoded valuation route.
    /// @return startCap The starting market cap, in the quote token's base units.
    /// @return usd Declared USD cap with 18 decimals, returned unchanged.
    function _startCap(uint256 startingMarketCapUsd, address quote, bytes memory route)
        private
        view
        returns (uint256 startCap, uint256 usd)
    {
        usd = startingMarketCapUsd;

        if (route.length == 32) {
            startCap = abi.decode(route, (uint256));
            if (startCap < MIN_DIRECT_START_CAP || startCap > MAX_DIRECT_START_CAP) revert InvalidStartingMarketCap();
            return (startCap, usd);
        }

        uint256 defaultQuote;
        bool defaultQualified;
        try valuation.priceInfoDetailed(quote, usd) returns (uint256 amt, uint8, uint256, bool qual) {
            defaultQuote = amt;
            defaultQualified = qual;
        } catch {
            try valuation.amountForUsd(quote, usd) returns (uint256 amt) {
                defaultQuote = amt;
            } catch {}
        }

        if (route.length == 0 || (defaultQualified && defaultQuote != 0)) {
            startCap = defaultQuote;
        } else {
            startCap = valuation.amountForUsdVia(quote, usd, route);
            if (defaultQuote > startCap) startCap = defaultQuote;
        }

        if (startCap == 0 || startCap > MAX_DIRECT_START_CAP) revert InvalidStartingMarketCap();
    }
}
