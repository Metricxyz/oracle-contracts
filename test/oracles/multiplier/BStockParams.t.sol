// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";

import {MultiplierOracle} from "../../../contracts/oracles/multiplier/MultiplierOracle.sol";
import {BStockParams} from "../../../contracts/oracles/multiplier/BStockParams.sol";
import {IBStockPauseManager} from "../../../contracts/interfaces/IBStock.sol";

import {TestOracle} from "../../utils/TestOracle.sol";
import {MockPoolFactory} from "../../mocks/MockPoolFactory.sol";

/// @notice The bStock pause manager: halts one token or every token.
contract MockBStockPauseManager is IBStockPauseManager {
    mapping(address => bool) public pausedTokens;
    bool public allTokensPaused;

    function isTokenPaused(address token) external view returns (bool) {
        return pausedTokens[token];
    }

    function setTokenPaused(address token, bool p) external {
        pausedTokens[token] = p;
    }

    function setAllTokensPaused(bool p) external {
        allTokensPaused = p;
    }
}

/// @notice A bStock's multiplier surface, as BNB Chain's BEP-677 reference (ERC8056BaseUpgradeable)
///         behaves: changes are scheduled only, strictly in the future, and `uiMultiplier()` switches by
///         itself at the effective time.
contract MockBStock {
    uint256 internal _ui = 1e18;
    uint256 internal _next = 1e18;
    uint256 internal _nextAt = type(uint256).max;
    IBStockPauseManager public pauseManager;

    constructor(IBStockPauseManager manager) {
        pauseManager = manager;
    }

    function setPauseManager(IBStockPauseManager manager) external {
        pauseManager = manager;
    }

    function setUIMultiplier(uint256 m, uint256 at) external {
        require(m > 0 && at > block.timestamp && at < type(uint256).max);
        if (block.timestamp >= _nextAt) _ui = _next;
        _next = m;
        _nextAt = at;
    }

    function uiMultiplier() public view returns (uint256) {
        return block.timestamp >= _nextAt ? _next : _ui;
    }
}

/// @notice An ERC-8056 token without `pauseManager()`, e.g. a Robinhood Stock Token.
contract MockNoPauseManager {
    uint256 public uiMultiplier = 1e18;
    bool public oraclePaused;
}

contract BStockParamsTest is Test {
    uint16 private constant STALL = type(uint16).max;
    uint16 private constant SPREAD = 100; // 1 bp
    bytes32 private constant AAPL = keccak256("pyth:Equity.Index.AAPL/USD");

    TestOracle private underlying;
    MockPoolFactory private poolFactory;
    MultiplierOracle private oracle;
    BStockParams private params;
    MockBStockPauseManager private manager;
    MockBStock private token;
    bytes32 private feed;

    /// @dev This contract plays both the pool and the provider reading through it.
    function inSwap() external view returns (address) {
        return address(this);
    }

    function setUp() public {
        vm.warp(1_000_000);
        vm.deal(address(this), 1 ether);

        underlying = new TestOracle(address(this), 60);
        poolFactory = new MockPoolFactory();
        underlying.addApprovedFactory(address(poolFactory));
        oracle = new MultiplierOracle(address(this), underlying);
        underlying.addIntegrator(address(oracle));

        params = new BStockParams();
        oracle.addParamsAdapter(params);
        manager = new MockBStockPauseManager();
        token = new MockBStock(manager);
        feed = oracle.createFeed(AAPL, address(token), params);

        poolFactory.setPool(address(this), true);
        oracle.register{value: 1}(feed, address(this), address(poolFactory));
        _print(100e8);
    }

    function _print(uint64 p) internal {
        vm.warp(vm.getBlockTimestamp() + 1);
        underlying.setData(AAPL, p, SPREAD, 0, vm.getBlockTimestamp());
    }

    function _assertStalled() internal {
        (uint256 mid, uint256 spread,,) = oracle.price(feed, address(this));
        assertEq(mid, 0, "stalled mid");
        assertEq(spread, STALL, "stall sentinel");
    }

    function _assertQuotes(uint256 expected) internal {
        (uint256 mid, uint256 spread,,) = oracle.price(feed, address(this));
        assertEq(mid, expected, "scaled mid");
        assertEq(spread, SPREAD, "spread carried over");
    }

    function test_Version() public view {
        assertEq(params.version(), "2.0.0");
    }

    /// The token's current multiplier scales the share price; nothing pending, nothing halted.
    function test_ScalesByTheCurrentMultiplier() public {
        _assertQuotes(100e8);
        (uint256 m, bool p) = params.getOracleParams(address(token));
        assertEq(m, 1e18);
        assertFalse(p);

        token.setUIMultiplier(1.0007782237528078e18, vm.getBlockTimestamp() + 1);
        vm.warp(vm.getBlockTimestamp() + 1);
        _print(200e8);
        _assertQuotes(200.15564475e8); // NVDAB's live reinvested multiplier
    }

    /// A halt of this token, or of every bStock, stalls the feed until it is lifted.
    function test_PauseManagerHaltStalls() public {
        manager.setTokenPaused(address(token), true);
        _assertStalled();
        manager.setTokenPaused(address(token), false);
        _assertQuotes(100e8);

        manager.setAllTokensPaused(true);
        _assertStalled();
        manager.setAllTokensPaused(false);
        _assertQuotes(100e8);

        manager.setTokenPaused(makeAddr("anotherBStock"), true);
        _assertQuotes(100e8); // another token's halt is not this one's
    }

    /// The adapter reads no schedule: a pending change does not pause, and the switch is priced at
    /// once, against whatever the share price is then.
    function test_ScheduledSwitchIsPricedAtOnce() public {
        uint256 at = vm.getBlockTimestamp() + 1 days;
        token.setUIMultiplier(4e18, at);
        _assertQuotes(100e8);

        vm.warp(at - 1);
        underlying.setData(AAPL, 100e8, SPREAD, 0, vm.getBlockTimestamp());
        _assertQuotes(100e8);
        vm.warp(at);
        underlying.setData(AAPL, 100e8, SPREAD, 0, vm.getBlockTimestamp());
        _assertQuotes(400e8); // switched, the share not yet repriced: passed through as is
        underlying.setData(AAPL, 25e8, SPREAD, 0, vm.getBlockTimestamp());
        _assertQuotes(100e8); // 25 x 4
    }

    /// The issuer's halt is what covers a scheduled change: set across the switch, the feed stalls
    /// throughout and quotes on the new multiplier once it is lifted.
    function test_HaltCoversTheSwitch() public {
        uint256 at = vm.getBlockTimestamp() + 1 days;
        token.setUIMultiplier(4e18, at);
        manager.setTokenPaused(address(token), true);
        _assertStalled();
        vm.warp(at);
        underlying.setData(AAPL, 25e8, SPREAD, 0, vm.getBlockTimestamp());
        _assertStalled();
        manager.setTokenPaused(address(token), false);
        _assertQuotes(100e8);
    }

    /// A token without `pauseManager()`, or naming a pause manager that does not answer, stalls the read.
    function test_MissingOrBrokenPauseManagerStalls() public {
        MockNoPauseManager plain = new MockNoPauseManager();
        bytes32 plainFeed = oracle.createFeed(AAPL, address(plain), params);
        (uint256 mid, uint256 spread,,) = oracle.price(plainFeed, address(this));
        assertEq(mid, 0);
        assertEq(spread, STALL);
        vm.expectRevert();
        params.getOracleParams(address(plain));

        token.setPauseManager(IBStockPauseManager(address(0)));
        _assertStalled();
        token.setPauseManager(IBStockPauseManager(makeAddr("noCode")));
        _assertStalled();
        token.setPauseManager(IBStockPauseManager(address(new MockNoPauseManager())));
        _assertStalled();

        token.setPauseManager(manager);
        _assertQuotes(100e8);
    }

    /// The whole read stays far below the oracle's adapter gas cap.
    function test_GasWithinTheAdapterCap() public {
        uint256 before = gasleft();
        params.getOracleParams(address(token));
        uint256 used = before - gasleft();
        assertLt(used, oracle.ADAPTER_GAS_LIMIT() / 4);
    }
}
