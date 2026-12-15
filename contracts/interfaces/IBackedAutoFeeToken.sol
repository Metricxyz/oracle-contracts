// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice The reads XStocksParams makes on an xStocks token (Backed Assets' `BackedAutoFeeTokenImplementation`
///         on EVM chains). The token rebases: `balanceOf` is shares × multiplier, so one whole token is one
///         underlying share; XStocksParams reads the multiplier through the token's ERC-4626 wrapper.
interface IBackedAutoFeeToken {
    function decimals() external view returns (uint8);

    /// @notice True while the issuer has transfers paused.
    function isPaused() external view returns (bool);
}
