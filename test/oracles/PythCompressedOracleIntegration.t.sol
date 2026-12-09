// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {PythLazer} from "pyth-lazer-sdk/PythLazer.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {PythCompressedOracle} from "../../contracts/oracles/providers/PythCompressedOracle.sol";
import {PythOracle} from "../../contracts/oracles/providers/PythOracle.sol";
import {IOffchainOracle} from "../../contracts/interfaces/IOffchainOracle.sol";
import {IPricedOracle} from "../../contracts/interfaces/IPricedOracle.sol";
import {IPool} from "../../contracts/interfaces/IPoolFactory.sol";
import {IAnchoredProviderFactory} from "../../contracts/interfaces/IAnchoredProviderFactory.sol";
import {PriceProvider} from "../../contracts/PriceProvider.sol";
import {AnchoredPriceProvider} from "../../contracts/AnchoredPriceProvider.sol";
import {LazerTestPayload} from "../utils/LazerTestPayload.sol";
import {PackedEvmPayload} from "../utils/PackedEvmPayload.sol";
import {MockPool} from "../mocks/MockPool.sol";
import {MockPoolFactory} from "../mocks/MockPoolFactory.sol";

/// @dev Groups two attributed reads into one external call for the gas comparison.
contract ReviewReadPair {
    function read(address oracle, bytes32 first, bytes32 second, address pool) external {
        IPricedOracle(oracle).price(first, pool);
        IPricedOracle(oracle).price(second, pool);
    }
}

/// @dev End-to-end and read-access invariants of PythCompressedOracle with both price providers. Source
///      coverage checks compare against the quote before Pyth packed it.
contract PythCompressedOracleIntegrationTest is Test {
    PythCompressedOracle oracle;
    PythLazer lazer;
    MockPoolFactory factory;
    uint256 constant TS = 1_771_339_368_200_000;
    uint256 constant Q64 = 1 << 64;

    function setUp() public {
        vm.deal(address(this), 10 ether);
        address authority = makeAddr("authority");
        PythLazer impl = new PythLazer();
        lazer = PythLazer(
            address(
                new TransparentUpgradeableProxy(
                    address(impl), authority, abi.encodeWithSelector(PythLazer.initialize.selector, authority)
                )
            )
        );
        vm.prank(authority);
        lazer.updateTrustedSigner(LazerTestPayload.signer(), 3_000_000_000_000_000);
        oracle = new PythCompressedOracle(address(this), address(lazer), 60);
        oracle.addIntegrator(address(this));
        factory = new MockPoolFactory();
        oracle.addApprovedFactory(address(factory));
        _fund(address(oracle));
        vm.warp(TS / 1_000_000);
    }

    function _fund(address target) internal {
        (bool ok,) = target.call{value: 1 ether}("");
        require(ok, "funding failed");
    }

    function _ids(uint32 first, uint256 count) internal pure returns (uint32[] memory ids) {
        ids = new uint32[](count);
        for (uint256 i; i < count; ++i) {
            ids[i] = first + uint32(i);
        }
    }

    function _lane(uint256 exponent, uint256 mantissa, uint256 confidence) internal pure returns (uint256) {
        return PackedEvmPayload.lane(exponent, mantissa, confidence);
    }

    function _payload(uint32[] memory ids, uint256 lane, uint256 timestamp) internal pure returns (bytes memory) {
        return PackedEvmPayload.uniform(ids, lane, PackedEvmPayload.AT_PAYLOAD_TIME, timestamp);
    }

    function _envelope(uint32[] memory ids, uint256 lane, uint256 timestamp) internal pure returns (bytes memory) {
        return LazerTestPayload.signAndWrap(_payload(ids, lane, timestamp));
    }

    function _envelope(uint32[] memory ids, uint256 lane, uint256 marker, uint256 timestamp)
        internal
        pure
        returns (bytes memory)
    {
        return LazerTestPayload.signAndWrap(PackedEvmPayload.uniform(ids, lane, marker, timestamp));
    }

    function _call(address target, bytes memory data) internal {
        (bool ok, bytes memory reason) = target.call(data);
        if (!ok) assembly { revert(add(reason, 32), mload(reason)) }
    }

    function _register(address provider, bytes32 feedId) internal returns (MockPool pool) {
        pool = new MockPool(provider);
        factory.setPool(address(pool), true);
        oracle.register{value: 1}(feedId, address(pool), address(factory));
    }

    function _plain(bytes32 feedId, uint256 staleness) internal returns (PriceProvider provider, MockPool pool) {
        provider = new PriceProvider(address(this), address(oracle), feedId, 0, staleness, address(1), address(2));
        pool = _register(address(provider), feedId);
    }

    function _anchored(bytes32 first, bytes32 second) internal returns (MockPool pool) {
        AnchoredPriceProvider provider = new AnchoredPriceProvider(
            address(this),
            address(oracle),
            first,
            second,
            1,
            60,
            1e18,
            false,
            0,
            address(1),
            address(2),
            IAnchoredProviderFactory.InitialConfig(address(0), 60, 60, 1e18, 1e18)
        );
        pool = _register(address(provider), first);
        if (second != bytes32(0)) oracle.register{value: 1}(second, address(pool), address(factory));
    }

    function testFuzzBatchKeepsMaximumTimestamp(uint64 a, uint64 b, uint64 c) public {
        uint32[] memory ids = _ids(7, 2);
        uint256[3] memory times =
            [TS - bound(a, 0, 1_000_000), TS - bound(b, 0, 1_000_000), TS - bound(c, 0, 1_000_000)];
        bytes memory batch;
        uint256 newest;
        uint256 expected;
        for (uint256 i; i < 3; ++i) {
            batch = bytes.concat(batch, _envelope(ids, _lane(2, 10_000 * (i + 1), 100), times[i]));
            if (times[i] > newest) {
                newest = times[i];
                expected = (i + 1) * 100e8;
            }
        }
        _call(address(oracle), batch);
        for (uint8 i; i < 2; ++i) {
            (uint256 mid,,, uint256 refTime) = oracle.integratorPrice(oracle.feedIdOf(ids, i));
            assertEq(mid, expected);
            assertEq(refTime, newest / 1_000_000);
        }
    }

    function testStaleEnvelopeNeedsNoValidSignatureOrFee() public {
        uint32[] memory ids = _ids(0, 1);
        _call(address(oracle), _envelope(ids, _lane(2, 10_000, 100), TS));
        bytes memory old = _envelope(ids, _lane(2, 20_000, 100), TS);
        old[4] ^= 0x01;
        vm.deal(address(oracle), 0);
        vm.expectCall(address(lazer), abi.encodeWithSelector(PythLazer.verifyUpdate.selector), 0);
        _call(address(oracle), old);
        (uint256 mid,,,) = oracle.integratorPrice(oracle.feedIdOf(ids, 0));
        assertEq(mid, 100e8);
    }

    function testInvalidLaterEnvelopeRollsBackWholeBatch() public {
        uint32[] memory ids = _ids(7, 1);
        bytes memory valid = _envelope(ids, _lane(2, 10_000, 100), TS);
        bytes memory invalid = _envelope(_ids(8, 1), _lane(2, 10_000, 100), TS);
        invalid[4] ^= 0x01;
        uint256 balance = address(oracle).balance;
        (bool ok,) = address(oracle).call(bytes.concat(valid, invalid));
        assertFalse(ok);
        assertEq(address(oracle).balance, balance);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.FeedNotFound.selector, feedId));
        oracle.integratorPrice(feedId);
    }

    function testFutureUpdatePreservesWordAndAllowsFollowingUpdate() public {
        uint32[] memory ids = _ids(7, 4);
        bytes32 feedId = oracle.feedIdOf(ids, 3);
        _call(address(oracle), _envelope(ids, _lane(2, 10_000, 100), TS));
        vm.recordLogs();
        _call(address(oracle), _envelope(ids, _lane(2, 30_000, 100), TS + 61_000_000));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 4);
        for (uint256 i; i < 4; ++i) {
            assertEq(logs[i].topics[0], IOffchainOracle.FeedSkippedFutureTimestamp.selector);
            assertEq(logs[i].topics[1], oracle.feedIdOf(ids, uint8(i)));
        }
        (uint256 mid,,,) = oracle.integratorPrice(feedId);
        assertEq(mid, 100e8);
        _call(address(oracle), _envelope(ids, _lane(2, 20_000, 100), TS + 1));
        (mid,,,) = oracle.integratorPrice(feedId);
        assertEq(mid, 200e8);
    }

    function testReservedAndVersionBitsCannotAliasGuardedFeed() public {
        uint32[] memory ids = _ids(0, 4);
        _call(address(oracle), _envelope(ids, _lane(2, 10_000, 100), TS));
        bytes32 good = oracle.feedIdOf(ids, 0);
        oracle.setPriceGuard(good, 101e8, 102e8);
        for (uint256 bit = 8; bit < 112; ++bit) {
            _assertNotFound(bytes32(uint256(good) ^ (uint256(1) << bit)));
        }
        for (uint256 bit = 248; bit < 256; ++bit) {
            _assertNotFound(bytes32(uint256(good) ^ (uint256(1) << bit)));
        }
        for (uint256 count; count < 256; ++count) {
            if (count != 4) _assertNotFound(bytes32((uint256(good) & ~(uint256(255) << 112)) | (count << 112)));
        }
    }

    function _assertNotFound(bytes32 feedId) internal {
        vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.FeedNotFound.selector, feedId));
        oracle.integratorPrice(feedId);
    }

    function testPriceErrorPrecedence() public {
        uint32[] memory ids = _ids(7, 1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        address pool = makeAddr("pool");
        oracle.setBlacklist(address(this), true);
        vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.FeedNotFound.selector, feedId));
        oracle.price(feedId, address(0));
        _call(address(oracle), _envelope(ids, _lane(2, 10_000, 100), TS));
        vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.Blacklisted.selector, address(this)));
        oracle.price(feedId, address(0));
        oracle.setBlacklist(address(this), false);
        oracle.setBlacklist(pool, true);
        vm.expectRevert(IOffchainOracle.InvalidInSwap.selector);
        oracle.price(feedId, address(0));
        vm.mockCall(pool, abi.encodeWithSelector(IPool.inSwap.selector), abi.encode(address(this)));
        vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.Blacklisted.selector, pool));
        oracle.price(feedId, pool);
        oracle.setBlacklist(pool, false);
        vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.NotRegistered.selector, feedId, pool));
        oracle.price(feedId, pool);
    }

    function testIntegratorErrorPrecedence() public {
        uint32[] memory ids = _ids(7, 1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        oracle.removeIntegrator(address(this));
        oracle.setBlacklist(address(this), true);
        vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.FeedNotFound.selector, feedId));
        oracle.integratorPrice(feedId);
        _call(address(oracle), _envelope(ids, _lane(2, 10_000, 100), TS));
        vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.Blacklisted.selector, address(this)));
        oracle.integratorPrice(feedId);
        oracle.setBlacklist(address(this), false);
        vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.NotWhitelisted.selector, address(this)));
        oracle.integratorPrice(feedId);
    }

    function testOriginZeroBypassesPoolGateOnly() public {
        uint32[] memory ids = _ids(7, 1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        _call(address(oracle), _envelope(ids, _lane(2, 10_000, 100), TS));
        vm.prank(address(this), address(0));
        (uint256 mid,,,) = oracle.price(feedId, address(0));
        assertEq(mid, 100e8);
        oracle.setBlacklist(address(this), true);
        vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.Blacklisted.selector, address(this)));
        vm.prank(address(this), address(0));
        oracle.price(feedId, address(0));
    }

    function testPriceGuardAppliesToBothProviders() public {
        uint32[] memory ids = _ids(7, 1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        _call(address(oracle), _envelope(ids, _lane(2, 10_000, 100), TS));
        (, MockPool plain) = _plain(feedId, 60);
        MockPool anchored = _anchored(feedId, bytes32(0));
        oracle.setPriceGuard(feedId, 101e8, 102e8);
        vm.expectRevert(PriceProvider.FeedStalled.selector);
        plain.getQuote();
        vm.expectRevert(AnchoredPriceProvider.FeedStalled.selector);
        anchored.getQuote();
    }

    function testUnavailableConfidenceHaltsBothProviders() public {
        uint32[] memory ids = _ids(7, 1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        _call(address(oracle), _envelope(ids, _lane(2, 10_000, 0xFFFF), TS));
        (, MockPool plain) = _plain(feedId, 60);
        MockPool anchored = _anchored(feedId, bytes32(0));
        vm.expectRevert(PriceProvider.FeedStalled.selector);
        plain.getQuote();
        vm.expectRevert(AnchoredPriceProvider.FeedStalled.selector);
        anchored.getQuote();
    }

    function _anchoredWithMultiplier(bytes32 feedId, uint256 multiplier) internal returns (MockPool pool) {
        AnchoredPriceProvider provider = new AnchoredPriceProvider(
            address(this),
            address(oracle),
            feedId,
            bytes32(0),
            1,
            60,
            1e18,
            false,
            0,
            address(1),
            address(2),
            IAnchoredProviderFactory.InitialConfig(address(0), 60, 60, multiplier, multiplier)
        );
        pool = _register(address(provider), feedId);
    }

    /// @dev The stored confidence plus one meets each provider's limit exactly: PriceProvider quotes up
    ///      to a spread of 50_000 (5%), whatever its confidenceParam; AnchoredPriceProvider below 65_534,
    ///      whatever its multiplier — both limits apply to the raw spread, before it is scaled.
    function testConfidenceAtEachProviderLimit() public {
        uint256[5] memory stored = [uint256(49_999), 50_000, 65_532, 65_533, 65_534];
        bool[5] memory plainQuotes = [true, false, false, false, false];
        bool[5] memory anchoredQuotes = [true, true, true, false, false];
        for (uint256 i; i < stored.length; ++i) {
            // forge-lint: disable-next-line(unsafe-typecast)
            uint32[] memory ids = _ids(uint32(100 + i), 1);
            bytes32 feedId = oracle.feedIdOf(ids, 0);
            _call(address(oracle), _envelope(ids, _lane(2, 10_000, stored[i]), TS));
            (, MockPool plainAtZero) = _plain(feedId, 60);
            (PriceProvider oneTimes, MockPool plainAtOne) = _plain(feedId, 60);
            oneTimes.setConfidenceParam(10_000);
            MockPool[2] memory plain = [plainAtZero, plainAtOne];
            MockPool[2] memory anchored = [_anchoredWithMultiplier(feedId, 1e18), _anchoredWithMultiplier(feedId, 0)];
            for (uint256 k; k < 2; ++k) {
                if (plainQuotes[i]) {
                    plain[k].getQuote();
                } else {
                    vm.expectRevert(PriceProvider.FeedStalled.selector);
                    plain[k].getQuote();
                }
            }
            for (uint256 k; k < 2; ++k) {
                if (anchoredQuotes[i]) {
                    anchored[k].getQuote();
                } else {
                    vm.expectRevert(AnchoredPriceProvider.FeedStalled.selector);
                    anchored[k].getQuote();
                }
            }
        }
    }

    function testUnboundedAgeHaltsBothProvidersAndKeepsThePrice() public {
        uint32[] memory ids = _ids(7, 1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        _call(address(oracle), _envelope(ids, _lane(2, 10_000, 100), PackedEvmPayload.UNBOUNDED, TS));
        (uint256 mid,,, uint256 refTime) = oracle.integratorPrice(feedId);
        assertEq(mid, 100e8);
        assertEq(refTime, 0);
        (, MockPool plain) = _plain(feedId, 60);
        MockPool anchored = _anchored(feedId, bytes32(0));
        vm.expectRevert(PriceProvider.FeedStalled.selector);
        plain.getQuote();
        vm.expectRevert(AnchoredPriceProvider.FeedStalled.selector);
        anchored.getQuote();
    }

    /// @dev A provider's staleness budget runs from the source time the marker bounds: the whole budget
    ///      for marker 0, one second less for marker 1, five less for marker 2.
    function testMarkerSetsWhatIsLeftOfTheStalenessBudget() public {
        uint256[3] memory budgets = [uint256(1), 2, 6];
        for (uint256 marker; marker < 3; ++marker) {
            // forge-lint: disable-next-line(unsafe-typecast)
            uint32[] memory ids = _ids(uint32(10 + marker), 1);
            bytes32 feedId = oracle.feedIdOf(ids, 0);
            _call(address(oracle), _envelope(ids, _lane(2, 10_000, 100), marker, TS));
            (, MockPool pool) = _plain(feedId, budgets[marker]);
            pool.getQuote();
            vm.warp(block.timestamp + 1);
            pool.getQuote();
            vm.warp(block.timestamp + 1);
            vm.expectRevert(PriceProvider.FeedStalled.selector);
            pool.getQuote();
            vm.warp(TS / 1_000_000);
        }
    }

    function testAnchoredSyntheticReadsTwoLanesAndHaltsOnEitherStall() public {
        uint32[] memory ids = _ids(7, 2);
        _call(address(oracle), _envelope(ids, _lane(2, 10_000, 100), TS));
        MockPool pool = _anchored(oracle.feedIdOf(ids, 0), oracle.feedIdOf(ids, 1));
        (uint128 bid, uint128 ask, uint128 ref) = pool.getQuote();
        assertEq(ref, Q64);
        assertLt(bid, ref);
        assertGt(ask, ref);
        bytes memory payload = _payload(ids, _lane(2, 10_000, 100), TS + 1);
        // Lane 1, the quote leg: no price.
        for (uint256 i = 28; i < 34; ++i) {
            payload[i] = 0xff;
        }
        _call(address(oracle), LazerTestPayload.signAndWrap(payload));
        vm.expectRevert(AnchoredPriceProvider.FeedStalled.selector);
        pool.getQuote();
    }

    function testNewUnavailablePriceReplacesLastLiveValue() public {
        uint32[] memory ids = _ids(7, 1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        _call(address(oracle), _envelope(ids, _lane(2, 10_000, 100), TS));
        vm.recordLogs();
        _call(address(oracle), _envelope(ids, type(uint48).max, TS + 1));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1, "going into a halt is notarized, so it can be ordered ahead of reads");
        assertEq(logs[0].topics[0], IOffchainOracle.FeedUpdated.selector);
        assertEq(logs[0].topics[1], feedId);
        (uint256 mid, uint256 confidence, uint16 spread,) = oracle.integratorPrice(feedId);
        assertEq(mid, 0);
        assertEq(confidence, type(uint16).max);
        assertEq(spread, type(uint16).max);
        _call(address(oracle), _envelope(ids, _lane(2, 20_000, 100), TS + 1));
        (mid,,,) = oracle.integratorPrice(feedId);
        assertEq(mid, 0, "equal timestamp cannot replace the unavailable value");
        _call(address(oracle), _envelope(ids, _lane(2, 20_000, 100), TS + 2));
        (mid,,,) = oracle.integratorPrice(feedId);
        assertEq(mid, 200e8);
    }

    /// @dev Rust pack_price(6_713_436_250_000, -8) = (67_134_362, 3), a half-to-even round down, and a
    ///      confidence below half a unit is stored as 0. With the confidence applied at 1× the ask still
    ///      covers the source price: 0 reads as one unit, more than the price's packing error.
    ///      A provider with confidenceParam 0 quotes no band at all and is not covered: a packed price
    ///      keeps about eight significant digits, not eight decimals (docs/pyth-compressed-oracle.md).
    function testPriceProviderAskCoversSourcePrice() public {
        uint32[] memory ids = _ids(7, 1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        _call(address(oracle), _envelope(ids, _lane(3, 67_134_362, 0), TS));
        (PriceProvider provider, MockPool pool) = _plain(feedId, 60);
        provider.setConfidenceParam(10_000);
        (, uint128 ask,) = pool.getQuote();
        uint256 sourcePrice = Math.mulDiv(6_713_436_250_000, Q64, 1e8, Math.Rounding.Ceil);
        assertGe(ask, sourcePrice, "ask covers source mid before decimal packing");
    }

    /// @dev A one-dollar source quote with 49 E8 confidence quanta rounds its relative confidence to 0.
    function testPriceProviderAskCoversSourceConfidence() public {
        uint32[] memory ids = _ids(7, 1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        _call(address(oracle), _envelope(ids, _lane(8, 100_000_000, 0), TS));
        (PriceProvider provider, MockPool pool) = _plain(feedId, 60);
        provider.setConfidenceParam(10_000);
        (, uint128 ask,) = pool.getQuote();
        uint256 upper = Math.mulDiv(100_000_049, Q64, 1e8, Math.Rounding.Ceil);
        assertGe(ask, upper, "one-times confidence includes original source interval");
    }

    function testAnchoredAskCoversSourcePrice() public {
        uint32[] memory ids = _ids(7, 1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        _call(address(oracle), _envelope(ids, _lane(3, 67_134_362, 0), TS));
        MockPool pool = _anchored(feedId, bytes32(0));
        (, uint128 ask,) = pool.getQuote();
        uint256 sourcePrice = Math.mulDiv(6_713_436_250_000, Q64, 1e8, Math.Rounding.Ceil);
        assertGe(ask, sourcePrice, "anchored ask covers source mid before decimal packing");
    }

    /// @dev Rust relative_hundredths_bps: `confidence × 1e6 / price`, rounded half up.
    function _encodeConfidence(uint256 price, uint256 confidence) internal pure returns (uint256 value) {
        value = (confidence * 1_000_000 + price / 2) / price;
        require(value <= 65_534);
    }

    /// @dev Nearest-even decimal normalization, evaluated from the original source mantissa.
    function _pack(uint256 price, uint256 negExponent) internal pure returns (uint256 exponent, uint256 mantissa) {
        uint256 divisor = 1;
        exponent = negExponent;
        for (;;) {
            mantissa = price / divisor;
            uint256 remainder = price % divisor;
            if (2 * remainder > divisor || (2 * remainder == divisor && mantissa % 2 != 0)) ++mantissa;
            if (exponent <= 31 && mantissa <= 0x7FFFFFF) return (exponent, mantissa);
            require(exponent != 0 && price / (divisor * 10) != 0);
            --exponent;
            divisor *= 10;
        }
    }

    function _assertSourceInterval(uint256 source, uint256 confidence, uint256 negExponent) internal {
        (uint256 exponent, uint256 mantissa) = _pack(source, negExponent);
        uint32[] memory ids = _ids(7, 1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        _call(address(oracle), _envelope(ids, _lane(exponent, mantissa, _encodeConfidence(source, confidence)), TS));
        (PriceProvider provider, MockPool plain) = _plain(feedId, 60);
        provider.setConfidenceParam(10_000);
        MockPool anchored = _anchored(feedId, bytes32(0));
        uint256 lower = Math.mulDiv(source - confidence, Q64, 10 ** negExponent);
        uint256 upper = Math.mulDiv(source + confidence, Q64, 10 ** negExponent, Math.Rounding.Ceil);
        (uint128 bid, uint128 ask,) = plain.getQuote();
        assertLe(bid, lower, "plain bid covers original source interval");
        assertGe(ask, upper, "plain ask covers original source interval");
        (bid, ask,) = anchored.getQuote();
        assertLe(bid, lower, "anchored bid covers original source interval");
        assertGe(ask, upper, "anchored ask covers original source interval");
    }

    function testFuzzBothProvidersCoverCombinedSourceRounding(
        uint64 priceSeed,
        uint64 confidenceSeed,
        uint8 exponentSeed
    ) public {
        uint256 negExponent = bound(exponentSeed, 8, 16);
        uint256 largestSource = Math.min(uint256(uint64(type(int64).max)), uint256(0x7FFFFFF) * 10 ** negExponent);
        uint256 source = bound(priceSeed, 134_217_728, largestSource);
        // Below the plain provider's 5% circuit breaker.
        uint256 confidence = bound(confidenceSeed, 0, source * 49_000 / 1_000_000);
        _assertSourceInterval(source, confidence, negExponent);
    }

    function testFuzzBothProvidersCoverUnchangedSmallMantissa(uint32 priceSeed, uint32 confidenceSeed) public {
        uint256 source = bound(priceSeed, 1, 0x7FFFFFF);
        uint256 confidence = bound(confidenceSeed, 0, source * 49_000 / 1_000_000);
        _assertSourceInterval(source, confidence, 8);
    }

    function testBothProvidersCoverRoundedPriceAndNearHalfUnitConfidence() public {
        _assertSourceInterval(6_713_436_250_000, 3_356_717, 8);
    }

    function testBothProvidersCoverSourceBelowFirstE8Quantum() public {
        _assertSourceInterval(999_999_996, 0, 17);
    }

    function testFuzzFutureTimestampUsesWholeSecondBoundary(uint32 fractionSeed) public {
        uint32[] memory ids = _ids(7, 1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        uint256 accepted = (block.timestamp + 60) * 1_000_000 + bound(fractionSeed, 0, 999_999);
        _call(address(oracle), _envelope(ids, _lane(2, 10_000, 100), accepted));
        (uint256 mid,,, uint256 refTime) = oracle.integratorPrice(feedId);
        assertEq(mid, 100e8);
        assertEq(refTime, block.timestamp + 60);
        uint256 rejected = (block.timestamp + 61) * 1_000_000;
        _call(address(oracle), _envelope(ids, _lane(2, 20_000, 100), rejected));
        (mid,,, refTime) = oracle.integratorPrice(feedId);
        assertEq(mid, 100e8, "first rejected second preserves the stored word");
        assertEq(refTime, block.timestamp + 60);
    }

    /// @dev A marker bounds the age relative to the payload time, which may run ahead of the block by
    ///      up to MAX_TIME_DRIFT: under marker 2, a payload two seconds ahead reads as three seconds old.
    function testMarkerBoundIsMeasuredFromThePayloadTime() public {
        uint32[] memory ids = _ids(7, 1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        _call(
            address(oracle), _envelope(ids, _lane(2, 10_000, 100), PackedEvmPayload.WITHIN_FIVE_SECONDS, TS + 2_000_000)
        );
        (,,, uint256 refTime) = oracle.integratorPrice(feedId);
        assertEq(block.timestamp - refTime, 3);
        (, MockPool pool) = _plain(feedId, 3);
        pool.getQuote();
    }

    /// @dev Isolated calls compare identical four-feed quotes. Gas is logged, not asserted as a constant; run
    ///      with `forge test --isolate` for whole-transaction numbers.
    function testGasComparisonFourLiveFeeds() public {
        uint8[] memory props = new uint8[](4);
        (props[0], props[1], props[2], props[3]) = (0, 4, 5, 12);
        PythOracle plain = new PythOracle(address(this), address(lazer), 60, props);
        _fund(address(plain));
        uint32[] memory ids = _ids(1, 4);
        bytes memory packed = _envelope(ids, _lane(2, 10_000, 100), TS);
        bytes[] memory feeds = new bytes[](4);
        for (uint32 i; i < 4; ++i) {
            feeds[i] = LazerTestPayload.buildFeed(i + 1, 10_000, -2, 1, uint64(TS));
        }
        bytes memory ordinary = abi.encodePacked(
            uint16(4),
            uint32(1),
            uint32(2),
            uint32(3),
            uint32(4),
            LazerTestPayload.signAndWrap(LazerTestPayload.buildPayload(uint64(TS), 1, feeds))
        );
        _call(address(oracle), packed);
        uint256 packedFirst = vm.lastCallGas().gasTotalUsed;
        _call(address(plain), ordinary);
        uint256 plainFirst = vm.lastCallGas().gasTotalUsed;
        packed = _envelope(ids, _lane(2, 10_000, 100), TS + 1_000);
        for (uint32 i; i < 4; ++i) {
            feeds[i] = LazerTestPayload.buildFeed(i + 1, 10_000, -2, 1, uint64(TS + 1_000));
        }
        ordinary = abi.encodePacked(
            uint16(4),
            uint32(1),
            uint32(2),
            uint32(3),
            uint32(4),
            LazerTestPayload.signAndWrap(LazerTestPayload.buildPayload(uint64(TS + 1_000), 1, feeds))
        );
        _call(address(oracle), packed);
        uint256 packedNew = vm.lastCallGas().gasTotalUsed;
        _call(address(plain), ordinary);
        uint256 plainNew = vm.lastCallGas().gasTotalUsed;
        _call(address(oracle), packed);
        uint256 packedOld = vm.lastCallGas().gasTotalUsed;
        _call(address(plain), ordinary);
        uint256 plainOld = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("packed first call", packedFirst);
        emit log_named_uint("plain first call", plainFirst);
        emit log_named_uint("packed advancing call", packedNew);
        emit log_named_uint("plain advancing call", plainNew);
        emit log_named_uint("packed superseded call", packedOld);
        emit log_named_uint("plain superseded call", plainOld);
        ReviewReadPair reader = new ReviewReadPair();
        address pool = makeAddr("gas pool");
        factory.setPool(pool, true);
        plain.addApprovedFactory(address(factory));
        bytes32 first = oracle.feedIdOf(ids, 0);
        bytes32 second = oracle.feedIdOf(ids, 1);
        oracle.register{value: 1}(first, pool, address(factory));
        oracle.register{value: 1}(second, pool, address(factory));
        plain.register{value: 1}(bytes32(uint256(1)), pool, address(factory));
        plain.register{value: 1}(bytes32(uint256(2)), pool, address(factory));
        vm.mockCall(pool, abi.encodeWithSelector(IPool.inSwap.selector), abi.encode(address(reader)));
        vm.prank(address(reader));
        oracle.price(first, pool);
        uint256 packedRead = vm.lastCallGas().gasTotalUsed;
        vm.prank(address(reader));
        plain.price(bytes32(uint256(1)), pool);
        uint256 plainRead = vm.lastCallGas().gasTotalUsed;
        reader.read(address(oracle), first, second, pool);
        uint256 packedPair = vm.lastCallGas().gasTotalUsed;
        reader.read(address(plain), bytes32(uint256(1)), bytes32(uint256(2)), pool);
        uint256 plainPair = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("packed single read call", packedRead);
        emit log_named_uint("plain single read call", plainRead);
        emit log_named_uint("packed pair with harness", packedPair);
        emit log_named_uint("plain pair with harness", plainPair);
        assertLt(packedNew, plainNew);
        assertLt(packedOld, plainOld);
    }

    function _plainUpdate(uint256 count, uint256 timestamp) internal pure returns (bytes memory update) {
        bytes[] memory feeds = new bytes[](count);
        update = abi.encodePacked(uint16(count));
        for (uint256 i; i < count; ++i) {
            // forge-lint: disable-next-line(unsafe-typecast)
            feeds[i] = LazerTestPayload.buildFeed(uint32(i + 1), 10_000, -2, 1, uint64(timestamp));
            // forge-lint: disable-next-line(unsafe-typecast)
            update = bytes.concat(update, abi.encodePacked(uint32(i + 1)));
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        update = bytes.concat(
            update, LazerTestPayload.signAndWrap(LazerTestPayload.buildPayload(uint64(timestamp), 1, feeds))
        );
    }

    /// @dev Sixteen feeds: one four-block envelope against one sixteen-feed PythOracle update. Logged, not
    ///      asserted as constants; run with `forge test --isolate` for whole-transaction numbers.
    function testGasComparisonSixteenFeeds() public {
        uint8[] memory props = new uint8[](4);
        (props[0], props[1], props[2], props[3]) = (0, 4, 5, 12);
        PythOracle plain = new PythOracle(address(this), address(lazer), 60, props);
        _fund(address(plain));
        uint32[] memory ids = _ids(1, 16);
        _call(address(oracle), _envelope(ids, _lane(2, 10_000, 100), TS));
        uint256 packedFirst = vm.lastCallGas().gasTotalUsed;
        _call(address(plain), _plainUpdate(16, TS));
        uint256 plainFirst = vm.lastCallGas().gasTotalUsed;
        _call(address(oracle), _envelope(ids, _lane(2, 10_000, 100), TS + 1_000));
        uint256 packedNew = vm.lastCallGas().gasTotalUsed;
        _call(address(plain), _plainUpdate(16, TS + 1_000));
        uint256 plainNew = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("packed first call, 16 feeds", packedFirst);
        emit log_named_uint("plain first call, 16 feeds", plainFirst);
        emit log_named_uint("packed advancing call, 16 feeds", packedNew);
        emit log_named_uint("plain advancing call, 16 feeds", plainNew);
        assertLt(packedNew, plainNew);
    }
}
