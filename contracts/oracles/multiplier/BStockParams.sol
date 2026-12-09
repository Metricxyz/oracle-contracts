// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IOracleParams} from "../../interfaces/IOracleParams.sol";
import {IScaledUIAmount} from "../../interfaces/IScaledUIAmount.sol";
import {IBStock, IBStockPauseManager} from "../../interfaces/IBStock.sol";

/// @notice Oracle params for Binance bStocks (BNB Smart Chain): BEP-20 tokens implementing BEP-677, BNB
///         Chain's adoption of ERC-8056. The token reports its multiplier (`uiMultiplier()`), passed through
///         as it is. It has no oracle pause flag: the issuer's only on-chain halt is the pause manager the
///         token names (`pauseManager()`), which stops the token's transfers, for this token
///         (`isTokenPaused`) or for every bStock (`allTokensPaused`). Either reads as `paused`, so a halted
///         token also stalls its feed. A token missing a getter, or naming a pause manager that does not
///         answer, makes the read revert, which MultiplierOracle turns into a stall. One deployment per chain
///         serves every such token.
///
///         BEP-677 changes the multiplier only by schedule, and `uiMultiplier()` switches by itself at the
///         effective time. The adapter reads no schedule: the switch is priced from the moment the token
///         reports it, and the issuer's halt is what covers a corporate action.
contract BStockParams is IOracleParams {
    string public constant version = "2.0.0";

    function getOracleParams(address token) external view returns (uint256 multiplier, bool paused) {
        IBStockPauseManager manager = IBStock(token).pauseManager();
        multiplier = IScaledUIAmount(token).uiMultiplier();
        paused = manager.allTokensPaused() || manager.isTokenPaused(token);
    }
}
