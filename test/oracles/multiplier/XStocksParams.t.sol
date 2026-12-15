// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";

import {MultiplierOracle} from "../../../contracts/oracles/multiplier/MultiplierOracle.sol";
import {XStocksParams} from "../../../contracts/oracles/multiplier/XStocksParams.sol";
import {IBackedAutoFeeToken} from "../../../contracts/interfaces/IBackedAutoFeeToken.sol";

import {TestOracle} from "../../utils/TestOracle.sol";
import {MockPoolFactory} from "../../mocks/MockPoolFactory.sol";

/// @notice The multiplier surface of Backed's BackedAutoFeeTokenImplementation, without the fee: the
///         announced multiplier takes effect by itself at its activation time, and a transfer after that
///         resets the activation time to 0.
contract MockXStock {
    uint8 public constant decimals = 18;
    bool public isPaused;
    uint256 public lastMultiplier = 1e18;
    uint256 public newMultiplier = 1e18;
    uint256 public newMultiplierActivationTime;

    function setPaused(bool p) external {
        isPaused = p;
    }

    function getCurrentMultiplier() public view returns (uint256, uint256, uint256) {
        return (block.timestamp < newMultiplierActivationTime ? lastMultiplier : newMultiplier, 0, 0);
    }

    /// @dev updateMultiplierValue: `at` at or before now applies the change at once.
    function update(uint256 next, uint256 at) external {
        touch();
        newMultiplier = next;
        if (at > block.timestamp) {
            newMultiplierActivationTime = at;
        } else {
            (newMultiplierActivationTime, lastMultiplier) = (0, next);
        }
    }

    /// @dev What any transfer does first: settles an activated change.
    function touch() public {
        (uint256 current,,) = getCurrentMultiplier();
        if (current != lastMultiplier) (lastMultiplier, newMultiplierActivationTime) = (current, 0);
    }
}

/// @notice The non-rebasing ERC-4626 wrapper over an xStock: one wrapped unit is one xStock share.
contract MockXStockWrapper {
    uint8 public constant decimals = 18;
    MockXStock public immutable asset;

    constructor(MockXStock xStock) {
        asset = xStock;
    }

    function convertToAssets(uint256 shares) external view returns (uint256) {
        (uint256 m,,) = asset.getCurrentMultiplier();
        return shares * m / 1e18;
    }
}

contract XStocksParamsTest is Test {
    uint256 private constant T0 = 1_000_000;
    bytes32 private constant AAPL = keccak256("pyth:Equity.US.AAPL/USD");
    uint16 private constant SPREAD = 100;

    MockXStock private xStock;
    MockXStockWrapper private wrapper;
    XStocksParams private params;

    function setUp() public {
        vm.warp(T0);
        xStock = new MockXStock();
        wrapper = new MockXStockWrapper(xStock);
        params = new XStocksParams();
    }

    function _assertParams(uint256 multiplier, bool paused) internal view {
        (uint256 m, bool p) = params.getOracleParams(address(wrapper));
        assertEq(m, multiplier, "multiplier");
        assertEq(p, paused, "paused");
    }

    function test_Version() public view {
        assertEq(params.version(), "2.0.0");
    }

    function test_MultiplierIsSharesPerWrappedToken() public {
        xStock.update(1.0032e18, vm.getBlockTimestamp());
        _assertParams(1.0032e18, false);
    }

    function test_TransferPauseStalls() public {
        xStock.setPaused(true);
        _assertParams(1e18, true);
        xStock.setPaused(false);
        _assertParams(1e18, false);
    }

    /// @dev The adapter reads no schedule: a pending change does not pause, and the switch is passed
    ///      through at its activation time, before and after the token's first transfer resets it.
    function test_ScheduledSwitchIsPassedThrough() public {
        uint256 at = vm.getBlockTimestamp() + 1 hours;
        xStock.update(10e18, at);
        _assertParams(1e18, false);
        vm.warp(at - 1);
        _assertParams(1e18, false);
        vm.warp(at);
        _assertParams(10e18, false);
        xStock.touch();
        assertEq(xStock.newMultiplierActivationTime(), 0);
        _assertParams(10e18, false);
    }

    function test_NonWrapperReverts() public {
        vm.expectRevert();
        params.getOracleParams(address(xStock));
    }

    /// @dev Through MultiplierOracle: a split is priced at once, and the xStock's transfer pause stalls the
    ///      stock feed until it is lifted.
    function test_OracleThroughASplit() public {
        TestOracle underlying = new TestOracle(address(this), 60);
        MockPoolFactory poolFactory = new MockPoolFactory();
        underlying.addApprovedFactory(address(poolFactory));
        MultiplierOracle oracle = new MultiplierOracle(address(this), underlying);
        underlying.addIntegrator(address(oracle));
        oracle.addParamsAdapter(params);
        bytes32 feed = oracle.createFeed(AAPL, address(wrapper), params);
        vm.deal(address(this), 1 ether);
        poolFactory.setPool(address(this), true);
        oracle.register{value: 1}(feed, address(this), address(poolFactory));

        underlying.setData(AAPL, 200e8, SPREAD, 0, vm.getBlockTimestamp());
        (uint256 mid,,,) = oracle.price(feed, address(this));
        assertEq(mid, 200e8);

        xStock.setPaused(true);
        xStock.update(10e18, vm.getBlockTimestamp());
        (mid,,,) = oracle.price(feed, address(this));
        assertEq(mid, 0, "stalled while the xStock is paused");

        vm.warp(vm.getBlockTimestamp() + 1 hours);
        underlying.setData(AAPL, 20e8, SPREAD, 0, vm.getBlockTimestamp());
        xStock.setPaused(false);
        (mid,,,) = oracle.price(feed, address(this));
        assertEq(mid, 200e8);
    }

    /// @dev This contract plays the pool for the oracle's gate.
    function inSwap() external view returns (address) {
        return address(this);
    }
}

interface IBackedAutoFeeTokenAdmin is IBackedAutoFeeToken {
    function getCurrentMultiplier() external view returns (uint256 multiplier, uint256 periodsPassed, uint256 nonce);
    function multiplierUpdater() external view returns (address);
    function lastTimeFeeApplied() external view returns (uint256);
    function periodLength() external view returns (uint256);
    function updateMultiplierValue(uint256 newMultiplier, uint256 oldMultiplier, uint256 activationTime) external;
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @notice Live AAPLx / wAAPLx on Ethereum; corporate actions are submitted as the token's multiplier
///         updater. Skipped without RPC_ETHEREUM.
contract XStocksParamsForkTest is Test {
    IBackedAutoFeeTokenAdmin private constant AAPLX =
        IBackedAutoFeeTokenAdmin(0x9d275685dC284C8eB1C79f6ABA7a63Dc75ec890a);
    address private constant WAAPLX = 0x943BF64D566c32A2Bcd41AC92FB63C111cC9De8f;
    /// @dev No change pending, no pause.
    uint256 private constant FORK_BLOCK = 26_327_880;

    XStocksParams private params;

    function setUp() public {
        string memory rpc = vm.envOr("RPC_ETHEREUM", string(""));
        vm.skip(bytes(rpc).length == 0);
        vm.createSelectFork(rpc, FORK_BLOCK);
        params = new XStocksParams();
    }

    function test_ReadsTheLiveMultiplier() public view {
        (uint256 current,,) = AAPLX.getCurrentMultiplier();
        (uint256 m, bool paused) = params.getOracleParams(WAAPLX);
        assertEq(m, current);
        assertFalse(paused);
    }

    /// @dev The token rejects activations past the current fee period: leave at least an hour of it.
    function _toFreshFeePeriod() internal {
        (, uint256 periodsPassed,) = AAPLX.getCurrentMultiplier();
        uint256 periodEnd = AAPLX.lastTimeFeeApplied() + AAPLX.periodLength() * (periodsPassed + 1);
        if (vm.getBlockTimestamp() + 1 hours >= periodEnd) vm.warp(periodEnd);
    }

    /// @dev Cold read, as in a swap: well under MultiplierOracle.ADAPTER_GAS_LIMIT.
    function test_ReadFitsTheOracleGasLimit() public {
        vm.cool(address(AAPLX));
        vm.cool(WAAPLX);
        vm.cool(address(params));
        uint256 before = gasleft();
        params.getOracleParams(WAAPLX);
        assertLt(before - gasleft(), 100_000);
    }

    /// @dev A live split, announced as the token's multiplier updater: nothing pauses, and the new
    ///      multiplier is read from the activation time on.
    function test_LiveSplitIsPassedThrough() public {
        _toFreshFeePeriod();
        (uint256 current,,) = AAPLX.getCurrentMultiplier();
        uint256 at = vm.getBlockTimestamp() + 1 hours;
        vm.prank(AAPLX.multiplierUpdater());
        AAPLX.updateMultiplierValue(current * 10, current, at);

        (uint256 m, bool paused) = params.getOracleParams(WAAPLX);
        assertEq(m, current);
        assertFalse(paused);

        vm.warp(at);
        (m, paused) = params.getOracleParams(WAAPLX);
        assertEq(m, current * 10);
        assertFalse(paused);
    }
}
