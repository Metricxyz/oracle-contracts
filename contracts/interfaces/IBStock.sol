// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice The issuer's halt switch for Binance bStocks (BNB Smart Chain): one contract, named by every
///         token through `pauseManager()`, that stops the transfers of one token or of all of them.
interface IBStockPauseManager {
    function isTokenPaused(address token) external view returns (bool);
    function allTokensPaused() external view returns (bool);
}

/// @notice The part of a bStock's surface beyond BEP-677 (ERC-8056) that BStockParams reads.
interface IBStock {
    function pauseManager() external view returns (IBStockPauseManager);
}
