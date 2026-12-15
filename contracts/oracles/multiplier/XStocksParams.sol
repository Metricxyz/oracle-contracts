// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IBackedAutoFeeToken} from "../../interfaces/IBackedAutoFeeToken.sol";
import {IOracleParams} from "../../interfaces/IOracleParams.sol";

/// @notice Oracle params for wrapped xStocks (Backed Assets) on EVM chains, e.g. wAAPLx over AAPLx on
///         Ethereum. The xStock itself rebases, so pools hold its ERC-4626 wrapper: `token` is the wrapper,
///         and the multiplier is the shares one whole wrapped token converts to, `convertToAssets` scaled to
///         WAD. Backed's wrapper prices from the xStock's multiplier, not from its own balance, so a
///         donation does not move it. The adapter does not check that `token` is Backed's wrapper: any
///         ERC-4626 over an xStock is read as one, so the feed's token is checked like any feed binding.
///         Anything that is not an ERC-4626 over an xStock makes the read revert, which MultiplierOracle
///         turns into a stall. One deployment per chain serves every xStock.
///
///         The issuer has no corporate-action pause flag. `paused` is the xStock's transfer pause
///         (`isPaused()`: the issuer has stopped the xStock); the wrapper's own pause stops the pool's
///         transfers by itself and is not read. The xStock switches its multiplier by itself at a scheduled
///         activation time. The adapter reads no schedule: the switch is priced from the moment the
///         wrapper reports it.
contract XStocksParams is IOracleParams {
    string public constant version = "2.0.0";

    uint256 internal constant WAD = 1e18;

    function getOracleParams(address token) external view returns (uint256 multiplier, bool paused) {
        IERC4626 wrapper = IERC4626(token);
        IBackedAutoFeeToken xStock = IBackedAutoFeeToken(wrapper.asset());
        multiplier = Math.mulDiv(wrapper.convertToAssets(10 ** wrapper.decimals()), WAD, 10 ** xStock.decimals());
        paused = xStock.isPaused();
    }
}
