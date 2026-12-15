// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IOracleParams} from "../../interfaces/IOracleParams.sol";
import {IOraclePausable, IScaledUIAmount} from "../../interfaces/IScaledUIAmount.sol";

/// @notice Oracle params for Robinhood Stock Tokens (Robinhood Chain), which report both values on the
///         token itself: the ERC-8056 multiplier (`uiMultiplier()`) and the issuer's corporate-action pause
///         flag (`oraclePaused()`), passed through as they are. A token missing either getter makes the read
///         revert, which MultiplierOracle turns into a stall. One deployment per chain serves every such
///         token.
///
///         Robinhood schedules its multiplier changes, and `uiMultiplier()` switches by itself at the
///         published effective time. The adapter reads no schedule: the switch is priced from the moment the
///         token reports it, and the issuer's pause flag is what covers a corporate action.
contract RobinhoodStockTokenParams is IOracleParams {
    string public constant version = "2.0.0";

    function getOracleParams(address token) external view returns (uint256 multiplier, bool paused) {
        multiplier = IScaledUIAmount(token).uiMultiplier();
        paused = IOraclePausable(token).oraclePaused();
    }
}
