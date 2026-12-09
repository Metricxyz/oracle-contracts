// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {PythLazer} from "pyth-lazer-sdk/PythLazer.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {PythCompressedOracle} from "../../contracts/oracles/providers/PythCompressedOracle.sol";
import {OracleBase} from "../../contracts/oracles/providers/OracleBase.sol";
import {PackedEvmLib} from "../../contracts/oracles/utils/PackedEvmLib.sol";
import {IOffchainOracle} from "../../contracts/interfaces/IOffchainOracle.sol";
import {IAnchoredProviderFactory} from "../../contracts/interfaces/IAnchoredProviderFactory.sol";
import {PriceProvider} from "../../contracts/PriceProvider.sol";
import {AnchoredPriceProvider} from "../../contracts/AnchoredPriceProvider.sol";
import {LazerTestPayload} from "../utils/LazerTestPayload.sol";
import {PackedEvmPayload} from "../utils/PackedEvmPayload.sol";
import {MockPool} from "../mocks/MockPool.sol";
import {MockPoolFactory} from "../mocks/MockPoolFactory.sol";

/// @dev Boundary cases: every padding bit, extreme ids, payload times near zero, the drift and the uint56 limit.
contract PythCompressedOracleEdgesTest is Test {
    PythCompressedOracle oracle;
    MockPoolFactory factory;
    uint256 constant TS = 1_771_339_368_200_000;
    /// @dev $100.00 with one cent of confidence: 100 hundredths of a bp, read back as 101.
    uint256 constant LIVE = (uint256(2) << 43) | (uint256(10_000) << 16) | 100;

    function setUp() public {
        vm.deal(address(this), 10 ether);
        PythLazer impl = new PythLazer();
        PythLazer lazer = PythLazer(
            address(
                new TransparentUpgradeableProxy(
                    address(impl),
                    makeAddr("proxy admin"),
                    abi.encodeWithSelector(PythLazer.initialize.selector, address(this))
                )
            )
        );
        lazer.updateTrustedSigner(LazerTestPayload.signer(), type(uint256).max);
        oracle = new PythCompressedOracle(address(this), address(lazer), 60);
        oracle.addIntegrator(address(this));
        factory = new MockPoolFactory();
        oracle.addApprovedFactory(address(factory));
        (bool funded,) = address(oracle).call{value: 1 ether}("");
        require(funded);
        vm.warp(TS / 1_000_000);
    }

    function _ids(uint256 count) internal pure returns (uint32[] memory ids) {
        ids = new uint32[](count);
        for (uint256 i; i < count; ++i) {
            ids[i] = uint32(i);
        }
    }

    function _payload(uint32[] memory ids, uint256 timestamp) internal pure returns (bytes memory) {
        return PackedEvmPayload.uniform(ids, LIVE, PackedEvmPayload.AT_PAYLOAD_TIME, timestamp);
    }

    function _push(bytes memory payload) internal {
        (bool ok, bytes memory reason) = address(oracle).call(LazerTestPayload.signAndWrap(payload));
        if (!ok) assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
    }

    function _reject(bytes memory payload) internal {
        (bool ok, bytes memory reason) = address(oracle).call(LazerTestPayload.signAndWrap(payload));
        assertFalse(ok, "nonzero padding is rejected");
        assertEq(bytes4(reason), PackedEvmLib.NonZeroPadding.selector);
    }

    function _pool(address provider, bytes32 feedId) internal returns (MockPool pool) {
        pool = new MockPool(provider);
        factory.setPool(address(pool), true);
        oracle.register{value: 1}(feedId, address(pool), address(factory));
    }

    function _providers(bytes32 feedId) internal returns (MockPool plain, MockPool anchored) {
        PriceProvider p = new PriceProvider(address(this), address(oracle), feedId, 0, 60, address(1), address(2));
        plain = _pool(address(p), feedId);
        AnchoredPriceProvider a = new AnchoredPriceProvider(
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
            IAnchoredProviderFactory.InitialConfig(address(0), 60, 60, 1e18, 1e18)
        );
        anchored = _pool(address(a), feedId);
    }

    function testEveryUnusedIdLaneAndMarkerBitIsRejected() public {
        for (uint256 count = 1; count < 4; ++count) {
            bytes memory payload = _payload(_ids(count), TS);
            for (uint256 slot = count; slot < 4; ++slot) {
                for (uint256 byteIndex; byteIndex < 4; ++byteIndex) {
                    for (uint256 bit; bit < 8; ++bit) {
                        uint256 at = 6 + 4 * slot + byteIndex;
                        payload[at] = bytes1(uint8(1 << bit));
                        _reject(payload);
                        payload[at] = 0;
                    }
                }
                for (uint256 byteIndex; byteIndex < 6; ++byteIndex) {
                    for (uint256 bit; bit < 8; ++bit) {
                        uint256 at = 22 + 6 * slot + byteIndex;
                        payload[at] = bytes1(uint8(1 << bit));
                        _reject(payload);
                        payload[at] = 0;
                    }
                }
                for (uint256 bit = 6 - 2 * slot; bit < 8 - 2 * slot; ++bit) {
                    payload[53] = bytes1(uint8(1 << bit));
                    _reject(payload);
                    payload[53] = 0;
                }
            }
        }
    }

    function testFuzzCanonicalIdsWithExtremeValuesRoundTrip(uint32 firstSeed, uint32 secondSeed) public {
        uint32[] memory ids = new uint32[](4);
        ids[1] = uint32(bound(firstSeed, 1, type(uint32).max - 2));
        ids[2] = uint32(bound(secondSeed, uint256(ids[1]) + 1, type(uint32).max - 1));
        ids[3] = type(uint32).max;
        _push(_payload(ids, TS));
        for (uint8 position; position < 4; ++position) {
            bytes32 feedId = oracle.feedIdOf(ids, position);
            uint256 expected = (uint256(1) << 248) | (uint256(ids[1]) << 184) | (uint256(ids[2]) << 152)
                | (uint256(ids[3]) << 120) | (uint256(4) << 112) | position;
            assertEq(feedId, bytes32(expected));
            (uint256 mid, uint256 confidence, uint16 spread, uint256 refTime) = oracle.integratorPrice(feedId);
            assertEq(mid, 100e8);
            assertEq(confidence, 101);
            assertEq(spread, type(uint16).max);
            assertEq(refTime, TS / 1_000_000);
        }
    }

    function testAcceptedFutureReferenceHaltsBothProvidersUntilBlockCatchesUp() public {
        uint32[] memory ids = _ids(1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        _push(_payload(ids, (block.timestamp + 6) * 1_000_000));
        (uint256 mid,,, uint256 refTime) = oracle.integratorPrice(feedId);
        assertEq(mid, 100e8, "payload within drift is stored");
        assertEq(refTime, block.timestamp + 6);
        (MockPool plain, MockPool anchored) = _providers(feedId);
        vm.expectRevert(PriceProvider.FeedStalled.selector);
        plain.getQuote();
        vm.expectRevert(AnchoredPriceProvider.FeedStalled.selector);
        anchored.getQuote();
        vm.warp(refTime);
        plain.getQuote();
        anchored.getQuote();
    }

    /// @dev A payload time within a marker's bound of zero reads as refTime 0, never as an underflow.
    function testEarlyPayloadReferenceSaturatesAndBothProvidersHalt() public {
        uint32[] memory ids = _ids(1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        for (uint256 timestamp = 1; timestamp <= 5_000_001; timestamp += 5_000_000) {
            _push(PackedEvmPayload.uniform(ids, LIVE, PackedEvmPayload.WITHIN_FIVE_SECONDS, timestamp));
            (uint256 mid,,, uint256 refTime) = oracle.integratorPrice(feedId);
            assertEq(mid, 100e8);
            assertEq(refTime, 0);
        }
        (MockPool plain, MockPool anchored) = _providers(feedId);
        vm.expectRevert(PriceProvider.FeedStalled.selector);
        plain.getQuote();
        vm.expectRevert(AnchoredPriceProvider.FeedStalled.selector);
        anchored.getQuote();
    }

    function testZeroTimestampDoesNotCreateFeed() public {
        uint32[] memory ids = _ids(1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        _push(_payload(ids, 0));
        vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.FeedNotFound.selector, feedId));
        oracle.integratorPrice(feedId);
    }

    function testBulkGetterAlwaysRemainsDisabled() public {
        bytes32[] memory feeds = new bytes32[](1);
        vm.expectRevert(OracleBase.ReadDisabled.selector);
        oracle.getOracleDataBulk(feeds);
        _push(_payload(_ids(1), TS));
        feeds[0] = oracle.feedIdOf(_ids(1), 0);
        vm.expectRevert(OracleBase.ReadDisabled.selector);
        oracle.getOracleDataBulk(feeds);
    }

    function testEveryChannelUsesTheSameTupleIdentity() public {
        uint32[] memory ids = _ids(1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        for (uint256 channel; channel < 256; ++channel) {
            bytes memory payload = _payload(ids, TS + channel * 1_000_000);
            payload[4] = bytes1(uint8(channel));
            vm.warp((TS + channel * 1_000_000) / 1_000_000);
            _push(payload);
            (uint256 mid,,, uint256 refTime) = oracle.integratorPrice(feedId);
            assertEq(mid, 100e8, "channel does not change tuple identity");
            assertEq(refTime, (TS + channel * 1_000_000) / 1_000_000);
        }
    }

    function testTupleCountSeparatesZeroPaddedIdsAndGuards() public {
        uint32[] memory one = _ids(1);
        uint32[] memory two = _ids(2);
        bytes32 first = oracle.feedIdOf(one, 0);
        bytes32 second = oracle.feedIdOf(two, 0);
        assertNotEq(first, second, "count is part of identity");
        oracle.setPriceGuard(first, 99e8, 101e8);
        _push(_payload(one, TS));
        vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.FeedNotFound.selector, second));
        oracle.integratorPrice(second);
        _push(_payload(two, TS - 1_000_000));
        (,,, uint256 firstTime) = oracle.integratorPrice(first);
        (,,, uint256 secondTime) = oracle.integratorPrice(second);
        assertEq(firstTime, TS / 1_000_000);
        assertEq(secondTime, (TS - 1_000_000) / 1_000_000);
        (uint128 minimum, uint128 maximum) = oracle.priceGuard(second);
        assertEq(minimum, 0);
        assertEq(maximum, 0);
    }

    function testMaximumTimestampIsSkippedAndDoesNotBlockCurrentData() public {
        uint32[] memory ids = _ids(1);
        bytes32 feedId = oracle.feedIdOf(ids, 0);
        _push(_payload(ids, type(uint56).max));
        vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.FeedNotFound.selector, feedId));
        oracle.integratorPrice(feedId);
        _push(_payload(ids, TS));
        (uint256 mid,,, uint256 refTime) = oracle.integratorPrice(feedId);
        assertEq(mid, 100e8);
        assertEq(refTime, TS / 1_000_000);
    }

    function testMaximumTimestampRoundTripsAtItsOwnBlockTime() public {
        vm.warp(uint256(type(uint56).max) / 1_000_000);
        uint32[] memory ids = _ids(1);
        _push(_payload(ids, type(uint56).max));
        (uint256 mid,,, uint256 refTime) = oracle.integratorPrice(oracle.feedIdOf(ids, 0));
        assertEq(mid, 100e8);
        assertEq(refTime, uint256(type(uint56).max) / 1_000_000);
    }

    function testFuzzEveryLaneAndMarkerHasDefinedSemantics(uint48 lane, uint8 markerSeed) public {
        uint256 marker = markerSeed & 3;
        uint32[] memory ids = _ids(1);
        _push(PackedEvmPayload.uniform(ids, lane, marker, TS));
        (uint256 mid, uint256 confidence, uint16 spread, uint256 refTime) =
            oracle.integratorPrice(oracle.feedIdOf(ids, 0));
        assertEq(spread, type(uint16).max, "no second spread");
        uint256[4] memory refTimes = [TS / 1_000_000, TS / 1_000_000 - 1, TS / 1_000_000 - 5, 0];
        assertEq(refTime, refTimes[marker], "the marker alone sets the reference time");
        if (uint256(lane) >> 16 == 0xFFFFFFFF) {
            assertEq(mid, 0);
            assertEq(confidence, type(uint16).max);
        } else {
            uint256 exponent = uint256(lane) >> 43;
            uint256 mantissa = (uint256(lane) >> 16) & 0x7FFFFFF;
            uint256 expected = exponent <= 8 ? mantissa * 10 ** (8 - exponent) : mantissa / 10 ** (exponent - 8);
            assertEq(mid, expected, "every lane follows decimal scaling");
            uint256 stored = uint256(lane) & 0xFFFF;
            assertEq(confidence, stored == 0xFFFF ? type(uint16).max : stored + 1);
        }
    }
}
