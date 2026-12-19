// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title TypeIds
/// @custom:project Krakt
/// @notice Registry identifiers shared by the factory, deployment script and launch clients.
library TypeIds {
    /// @notice Registry key for the Krakt token implementation with launch-time feature flags.
    bytes32 internal constant UNIFIED = keccak256("KRAKT_TYPE_UNIFIED");
}
