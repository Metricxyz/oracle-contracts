// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Attributed on-chain price read for pools: non-view, emits `PriceRead(pool, feedId)`. Gated oracles
///         (Pyth, Chainlink, multiplier) require `IPool(pool).inSwap() == msg.sender`, the pool registered for the
///         feed and neither caller nor pool blacklisted; the gate is skipped when `tx.origin == address(0)`. Declared
///         apart from IOffchainOracle so its implementers need not provide it.
interface IPricedOracle {
    /// @param feedId the feed to read
    /// @param pool the pool the read is for, forwarded by its price provider (the caller)
    /// @return midE8 mid price in quote-token units per base-token unit, 8 decimals: 1e8 = 1.0
    /// @return spreadE6 per-side relative uncertainty of the mid × 1e6: 100 = 1 bp, 10_000 = 1%;
    ///         65_534 = saturated and 65_535 = stalled, both unquotable
    /// @return spread1E6 a second spread × 1e6 with no defined meaning, set freely by the compressed oracle's pusher;
    ///         65_535 on the others. No provider reads it
    /// @return refTimestamp observation time, Unix seconds
    function price(bytes32 feedId, address pool)
        external
        returns (uint256 midE8, uint256 spreadE6, uint16 spread1E6, uint256 refTimestamp);
}
