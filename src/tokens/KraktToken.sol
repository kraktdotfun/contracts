// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {RewardBase} from "./RewardBase.sol";

/// @title KraktToken
/// @custom:project Krakt
/// @notice Fixed-supply ERC-20 with burn, EIP-2612 permits and immutable launch metadata.
/// @dev Each clone stores the feature mask, name, symbol and contract URI in its bytecode. RewardBase tracks active
/// rewards separately from the immutable launch mask.
contract KraktToken is RewardBase {
    /// @dev Offset of the low byte of the first ABI word after the 45-byte proxy runtime.
    uint256 private constant FEATURES_OFFSET = 0x4c;

    /// @notice Fixes the protocol addresses and locks the implementation, so only its clones can be initialized.
    /// @param factory_ The launch factory, the only address that may set a clone's module.
    /// @param adapter_ The liquidity adapter.
    /// @param poolManager_ The Uniswap v4 pool manager.
    /// @param hook_ The protocol's Uniswap v4 hook.
    /// @param feeLedger_ The fee ledger.
    /// @param router_ The protocol's router.
    constructor(
        address factory_,
        address adapter_,
        address poolManager_,
        address hook_,
        address feeLedger_,
        address router_
    ) RewardBase(factory_, adapter_, poolManager_, hook_, feeLedger_, router_) {
        _disableInitializers();
    }

    /// @notice Sets up a new clone and mints the whole supply. Runs once, in the transaction that creates the
    /// clone.
    /// @dev Reverts with `InvalidValue` when `supply` is zero or above 2^128 - 1, or the clone's feature set has an
    /// unknown bit or the escrow stream without rewards. Reverts when called a second time. On a token with
    /// rewards, a recipient that is not an excluded address starts earning with the mint.
    /// @param recipient Receives the whole supply.
    /// @param supply Initial mint in token base units with 18 decimals. Also bounds future balances for reward
    /// accounting.
    function initialize(address recipient, uint256 supply) external initializer {
        _mint(recipient, supply);
        __RewardBase_init();
    }

    /// @inheritdoc RewardBase
    /// @dev Reads one byte of the clone's own code, so a transfer never decodes the name, symbol or metadata
    /// pointer.
    function features() public view override returns (uint8 set) {
        assembly ("memory-safe") {
            mstore(0x00, 0)
            extcodecopy(address(), 0x1f, FEATURES_OFFSET, 0x01)
            set := mload(0x00)
        }
    }

    /// @notice The token name, read from the clone's code.
    /// @return value The name.
    function name() public view override returns (string memory value) {
        (, value,,) = _settings();
    }

    /// @notice The token symbol, read from the clone's code.
    /// @return value The symbol.
    function symbol() public view override returns (string memory value) {
        (,, value,) = _settings();
    }

    /// @notice Where apps find the token's image, description and links (ERC-7572), read from the clone's code. It
    /// cannot change.
    /// @return value The metadata pointer, or an empty string when the token was launched without one.
    function contractURI() external view returns (string memory value) {
        (,,, value) = _settings();
    }

    /// @dev Decodes the settings the clone was created with from its own code.
    function _settings() private view returns (uint8, string memory, string memory, string memory) {
        return abi.decode(Clones.fetchCloneArgs(address(this)), (uint8, string, string, string));
    }
}
