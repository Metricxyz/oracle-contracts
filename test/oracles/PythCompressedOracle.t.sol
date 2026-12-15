// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, Vm, stdStorage, StdStorage} from "forge-std/Test.sol";
import {PythLazer} from "pyth-lazer-sdk/PythLazer.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

import {PythCompressedOracle} from "../../contracts/oracles/providers/PythCompressedOracle.sol";
import {OracleBase} from "../../contracts/oracles/providers/OracleBase.sol";
import {PackedEvmLib} from "../../contracts/oracles/utils/PackedEvmLib.sol";
import {IOffchainOracle} from "../../contracts/interfaces/IOffchainOracle.sol";
import {IPool} from "../../contracts/interfaces/IPoolFactory.sol";
import {PriceProvider} from "../../contracts/PriceProvider.sol";
import {LazerTestPayload} from "../utils/LazerTestPayload.sol";
import {PackedEvmPayload} from "../utils/PackedEvmPayload.sol";
import {MockPoolFactory} from "../mocks/MockPoolFactory.sol";
import {MockPool} from "../mocks/MockPool.sol";

/// @dev A PythLazer whose verification returns bytes other than the ones it was given.
contract SubstitutingLazer {
    bytes public substitute;
    uint256 public verification_fee = 1 wei;

    constructor(bytes memory payload) {
        substitute = payload;
    }

    function verifyUpdate(bytes calldata) external payable returns (bytes memory, address) {
        return (substitute, address(0));
    }
}

/// @dev Exposes the read decoding and the usability predicate behind `FeedUpdated`.
contract PythCompressedOracleHarness is PythCompressedOracle {
    constructor() PythCompressedOracle(address(1), address(2), 60) {}

    function quote(uint256 word, uint256 position) external pure returns (uint256, uint256, uint256) {
        return _quote(word, position);
    }

    function isUsable(uint256 word, uint256 position) external pure returns (bool) {
        return _isUsable(word, position);
    }
}

contract PythCompressedOracleTest is Test {
    using stdStorage for StdStorage;

    PythCompressedOracle oracle;
    PythLazer pythLazer;
    MockPoolFactory factory;
    address owner;
    address pool;

    uint256 constant DRIFT = 60;
    uint16 constant STALL = type(uint16).max;

    /// @dev Pyth's golden vectors, pyth-network/pyth-lazer-public@294c2e5,
    ///      sdk/rust/protocol/src/payload/packed_evm/mod.rs. Payload time 1771339368200000 µs.
    ///      One feed: id 1, $67134.363 at exponent -3, confidence 43, marker 0.
    bytes constant GOLDEN_ONE_FEED =
        hex"4345564d0101000000010000000000000000000000001c00639b002b000000000000000000000000000000000000064b0615d1774000";
    /// @dev Four feeds on channel 2: ids 10, 20, 30, 40 at $100, $200, $300, $400, each with one cent of
    ///      confidence (100, 50, 33, 25), markers 0, 1, 3, 2.
    bytes constant GOLDEN_FOUR_FEEDS =
        hex"4345564d02040000000a000000140000001e0000002810002710006410004e20003210007530002110009c400019064b0615d177401e";
    /// @dev Five feeds: a full block with ids 1..4, feed 3 marked 3, then a block holding feed 5 alone.
    bytes constant GOLDEN_FIVE_FEEDS =
        hex"4345564d0105000000010000000200000003000000041c00639b002b1000271000641c00639b002b1c00639b002b064b0615d177400c00000005000000000000000000000000100027100064000000000000000000000000000000000000064b0615d1774000";
    uint256 constant GOLDEN_TS_US = 1_771_339_368_200_000;
    uint256 constant GOLDEN_TS = GOLDEN_TS_US / 1_000_000;

    function setUp() public {
        owner = makeAddr("owner");
        PythLazer impl = new PythLazer();
        TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(
            address(impl), owner, abi.encodeWithSelector(PythLazer.initialize.selector, owner)
        );
        pythLazer = PythLazer(address(proxy));
        vm.prank(owner);
        pythLazer.updateTrustedSigner(LazerTestPayload.signer(), 3000000000000000);

        oracle = new PythCompressedOracle(address(this), address(pythLazer), DRIFT);
        factory = new MockPoolFactory();
        oracle.addApprovedFactory(address(factory));
        pool = makeAddr("pool");
        factory.setPool(pool, true);

        vm.deal(address(this), 10 ether);
        (bool funded,) = address(oracle).call{value: 1 ether}("");
        require(funded, "fund");
        vm.warp(GOLDEN_TS + 2);
    }

    // ─── Helpers ──────────────────────────────────────────────────────

    /// @dev $100.00 (exponent -2, mantissa 10000) with one cent of confidence: 100 hundredths of a bp.
    function _plainLane() internal pure returns (uint256) {
        return PackedEvmPayload.lane(2, 10_000, 100);
    }

    function _ids(uint32 a) internal pure returns (uint32[] memory r) {
        r = new uint32[](1);
        r[0] = a;
    }

    function _ids(uint32 a, uint32 b, uint32 c, uint32 d) internal pure returns (uint32[] memory r) {
        r = new uint32[](4);
        (r[0], r[1], r[2], r[3]) = (a, b, c, d);
    }

    function _one(uint32 id, uint256 lane, uint256 marker, uint256 tsUs) internal pure returns (bytes memory) {
        return PackedEvmPayload.uniform(_ids(id), lane, marker, tsUs);
    }

    function _envelope(bytes memory payload) internal pure returns (bytes memory) {
        return LazerTestPayload.signAndWrap(payload);
    }

    function _push(bytes memory calldata_) internal {
        (bool ok, bytes memory err) = address(oracle).call(calldata_);
        if (!ok) {
            assembly {
                revert(add(err, 32), mload(err))
            }
        }
    }

    function _read(bytes32 feedId) internal returns (uint256 mid, uint256 spread0, uint16 spread1, uint256 refTime) {
        if (!oracle.registeredPool(feedId, pool)) oracle.register{value: 1}(feedId, pool, address(factory));
        vm.mockCall(pool, abi.encodeWithSelector(IPool.inSwap.selector), abi.encode(address(this)));
        return oracle.price(feedId, pool);
    }

    function _feedId(uint32[] memory ids, uint8 position) internal view returns (bytes32) {
        return oracle.feedIdOf(ids, position);
    }

    function _updatedFeeds(Vm.Log[] memory logs) internal pure returns (bytes32[] memory updated) {
        updated = new bytes32[](logs.length);
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IOffchainOracle.FeedUpdated.selector) updated[n++] = logs[i].topics[1];
        }
        assembly {
            mstore(updated, n)
        }
    }

    // ─── Golden vectors ───────────────────────────────────────────────

    function testGoldenOneFeed() public {
        bytes32 feedId = _feedId(_ids(1), 0);
        vm.expectEmit(true, false, false, false, address(oracle));
        emit IOffchainOracle.FeedUpdated(feedId);
        _push(_envelope(GOLDEN_ONE_FEED));

        (uint256 mid, uint256 spread0, uint16 spread1, uint256 refTime) = _read(feedId);
        assertEq(mid, 6_713_436_300_000, "67134363e-3 at 8 decimals");
        assertEq(spread0, 44, "confidence 43, plus one unit for Pyth's rounding");
        assertEq(spread1, STALL, "the format carries no second spread");
        assertEq(refTime, GOLDEN_TS, "marker 0: updated at the payload time");
    }

    function testGoldenFourFeeds() public {
        uint32[] memory ids = _ids(10, 20, 30, 40);
        vm.recordLogs();
        _push(_envelope(GOLDEN_FOUR_FEEDS));
        // Feed 30 carries a price but no bound on its age: it is stored, not notarized.
        bytes32[] memory updated = _updatedFeeds(vm.getRecordedLogs());
        assertEq(updated.length, 3, "one FeedUpdated per usable lane");
        assertEq(updated[0], _feedId(ids, 0));
        assertEq(updated[1], _feedId(ids, 1));
        assertEq(updated[2], _feedId(ids, 3));

        uint256[4] memory mids = [uint256(100e8), 200e8, 300e8, 400e8];
        uint256[4] memory spreads = [uint256(101), 51, 34, 26];
        uint256[4] memory refTimes = [GOLDEN_TS, GOLDEN_TS - 1, 0, GOLDEN_TS - 5];
        for (uint8 i; i < 4; ++i) {
            (uint256 mid, uint256 s0, uint16 s1, uint256 refTime) = _read(_feedId(ids, i));
            assertEq(mid, mids[i], "price");
            assertEq(s0, spreads[i], "confidence plus one unit");
            assertEq(s1, STALL);
            assertEq(refTime, refTimes[i], "payload time minus the marker's bound; 0 when unbounded");
        }
    }

    function testGoldenFiveFeedsTakesOneVerification() public {
        vm.expectCall(address(pythLazer), abi.encodeWithSelector(PythLazer.verifyUpdate.selector), 1);
        _push(_envelope(GOLDEN_FIVE_FEEDS));

        uint32[] memory first = _ids(1, 2, 3, 4);
        (uint256 mid, uint256 s0,, uint256 refTime) = _read(_feedId(first, 0));
        assertEq(mid, 6_713_436_300_000);
        assertEq(s0, 44);
        assertEq(refTime, GOLDEN_TS);
        (mid,,, refTime) = _read(_feedId(first, 2));
        assertEq(mid, 6_713_436_300_000, "a stale feed keeps its price");
        assertEq(refTime, 0, "and reads as unboundedly old");

        (mid, s0,, refTime) = _read(_feedId(_ids(5), 0));
        assertEq(mid, 100e8, "the second block is its own tuple");
        assertEq(s0, 101);
        assertEq(refTime, GOLDEN_TS);
    }

    // ─── Codecs ───────────────────────────────────────────────────────

    function testConfidenceReadsOneUnitAbovePyth() public {
        uint256[5] memory stored = [uint256(0), 43, 65_533, 65_534, 0xFFFF];
        uint256[5] memory read = [uint256(1), 44, 65_534, STALL, STALL];
        for (uint256 i; i < 5; ++i) {
            // forge-lint: disable-next-line(unsafe-typecast)
            uint32 id = uint32(700 + i);
            _push(_envelope(_one(id, PackedEvmPayload.lane(2, 10_000, stored[i]), 0, GOLDEN_TS_US)));
            (uint256 mid, uint256 s0,,) = _read(_feedId(_ids(id), 0));
            assertEq(mid, 100e8, "the price stands whatever the confidence");
            assertEq(s0, read[i]);
        }
    }

    /// @dev Pyth's encoder: `(confidence × 1e6 + price / 2) / price`, 0xFFFF when that exceeds 65_534.
    ///      The decoded spread0 must reach the exact ratio and exceed it by at most one and a half units.
    function testFuzzConfidenceCoversTheSourceRatio(uint64 priceSeed, uint64 confidenceSeed) public {
        uint256 price = bound(priceSeed, 1, uint64(type(int64).max));
        uint256 confidence = bound(confidenceSeed, 0, price * 65_534 / 1_000_000);
        uint256 stored = (confidence * 1_000_000 + price / 2) / price;
        vm.assume(stored < 65_534);
        _push(_envelope(_one(7, PackedEvmPayload.lane(2, 10_000, stored), 0, GOLDEN_TS_US)));
        (, uint256 s0,,) = _read(_feedId(_ids(7), 0));
        assertGe(s0 * price, confidence * 1_000_000, "never narrower than the source");
        assertLe(2 * s0 * price, 2 * confidence * 1_000_000 + 3 * price, "at most 1.5 units wider");
    }

    // ─── Staleness markers ────────────────────────────────────────────

    function testEachMarkerBoundsTheReferenceTime() public {
        uint32[] memory ids = _ids(1, 2, 3, 4);
        uint256[] memory lanes = new uint256[](4);
        uint256[] memory markers = new uint256[](4);
        for (uint256 i; i < 4; ++i) {
            lanes[i] = _plainLane();
            markers[i] = i;
        }
        _push(_envelope(PackedEvmPayload.build(1, ids, lanes, markers, GOLDEN_TS_US)));
        uint256[4] memory refTimes = [GOLDEN_TS, GOLDEN_TS - 1, GOLDEN_TS - 5, 0];
        for (uint8 i; i < 4; ++i) {
            (uint256 mid,,, uint256 refTime) = _read(_feedId(ids, i));
            assertEq(mid, 100e8, "the marker never removes the price");
            assertEq(refTime, refTimes[i]);
        }
    }

    function testNoPriceHaltsWhateverTheConfidenceAndMarker() public {
        uint256 noPrice = (uint256(0xFFFFFFFF) << 16) | 43;
        vm.recordLogs();
        _push(_envelope(_one(7, noPrice, 0, GOLDEN_TS_US)));
        assertEq(_updatedFeeds(vm.getRecordedLogs()).length, 0, "nothing to notarize");
        (uint256 mid, uint256 s0, uint16 s1, uint256 refTime) = _read(_feedId(_ids(7), 0));
        assertEq(mid, 0);
        assertEq(s0, STALL);
        assertEq(s1, STALL);
        assertEq(refTime, GOLDEN_TS, "the marker still reads");
    }

    // ─── FeedUpdated: usable before or after the write ────────────────

    /// @dev One single-feed state per index: its lane and marker, and whether the read is usable.
    function _state(uint256 i) internal pure returns (uint256 lane, uint256 marker, bool usable) {
        if (i == 0) return (_plainLane(), 0, true);
        if (i == 1) return (_plainLane(), 2, true); // usable, five seconds older
        if (i == 2) return ((uint256(0xFFFFFFFF) << 16) | 100, 0, false); // no price
        if (i == 3) return (PackedEvmPayload.lane(2, 10_000, 0xFFFF), 0, false); // no confidence
        if (i == 4) return (PackedEvmPayload.lane(2, 10_000, 65_534), 0, false); // reads as STALL
        if (i == 7) return (PackedEvmPayload.lane(2, 10_000, 65_533), 0, true); // usable here; providers halt
        if (i == 5) return (_plainLane(), 3, false); // unbounded age
        if (i == 6) return (PackedEvmPayload.lane(31, 1, 100), 0, false); // a price that floors to mid 0
        revert("no such state");
    }

    /// @dev Every transition between the states above, and every first write: FeedUpdated exactly when
    ///      the read is usable before or after the write.
    function testFeedUpdatedWhenUsableBeforeOrAfter() public {
        uint256 states = 8;
        for (uint256 from; from <= states; ++from) {
            for (uint256 to; to < states; ++to) {
                // forge-lint: disable-next-line(unsafe-typecast)
                uint32 id = uint32(1000 + 16 * from + to);
                bool usableBefore;
                if (from < states) {
                    (uint256 lane, uint256 marker, bool usable) = _state(from);
                    _push(_envelope(_one(id, lane, marker, GOLDEN_TS_US)));
                    usableBefore = usable;
                } // from == states: the first write
                (uint256 newLane, uint256 newMarker, bool usableAfter) = _state(to);
                vm.recordLogs();
                _push(_envelope(_one(id, newLane, newMarker, GOLDEN_TS_US + 1)));
                bytes32[] memory updated = _updatedFeeds(vm.getRecordedLogs());
                assertEq(updated.length, usableBefore || usableAfter ? 1 : 0, "usable before or after");
                if (updated.length == 1) assertEq(updated[0], _feedId(_ids(id), 0));
            }
        }
    }

    /// @dev The predicate behind FeedUpdated is the read's own verdict, for any word: exists, mid != 0,
    ///      spread0 != STALL_SPREAD, refTime != 0.
    function testFuzzUsableMeansTheReadIsUsable(uint256 word, uint8 positionSeed, uint8 shape) public {
        PythCompressedOracleHarness h = new PythCompressedOracleHarness();
        uint256 position = positionSeed % 4;
        // Steer some runs onto the edges: small timestamps, deep exponents, confidence near the top.
        if (shape % 4 == 1) word = (word & ~(uint256(type(uint56).max) << 8)) | (uint256(word % 7_000_000) << 8);
        if (shape % 4 == 2) word |= uint256(0x1F) << (251 - 48 * position);
        if (shape % 4 == 3) {
            word = (word & ~(uint256(0xFFFF) << (208 - 48 * position)))
                | (uint256(65_532 + (shape >> 2) % 4) << (208 - 48 * position));
        }
        (uint256 mid, uint256 spread0, uint256 refTime) = h.quote(word, position);
        bool exists = (word >> 8) & type(uint56).max != 0;
        assertEq(h.isUsable(word, position), exists && mid != 0 && spread0 != STALL && refTime != 0);
    }

    /// @dev Exact boundaries of each condition, in every slot: the payload time against each marker's
    ///      bound, the confidence against STALL_SPREAD, and the mantissa against the 8-decimal floor for
    ///      every exponent below −8.
    function testUsableAtEveryBoundary() public {
        PythCompressedOracleHarness h = new PythCompressedOracleHarness();
        uint256 live = _plainLane();
        uint256[3] memory bounds = [uint256(0), 1, 5];
        for (uint256 position; position < 4; ++position) {
            uint256 shift = 208 - 48 * position;
            for (uint256 marker; marker < 3; ++marker) {
                uint256 markerBits = marker << (6 - 2 * position);
                // The last microsecond of the bound's second reads refTime 0; the next one does not.
                uint256 inside = ((bounds[marker] * 1_000_000 + 999_999) << 8) | markerBits | (live << shift);
                uint256 past = (((bounds[marker] + 1) * 1_000_000) << 8) | markerBits | (live << shift);
                _assertUsable(h, inside, position, false);
                _assertUsable(h, past, position, true);
            }
            uint256 time = GOLDEN_TS_US << 8;
            _assertUsable(h, time | (uint256(3) << (6 - 2 * position)) | (live << shift), position, false);
            for (uint256 confidence = 65_532; confidence <= 0xFFFF; ++confidence) {
                uint256 word = time | (PackedEvmPayload.lane(2, 10_000, confidence) << shift);
                _assertUsable(h, word, position, confidence < 65_534);
            }
            _assertUsable(h, time | (PackedEvmPayload.lane(2, 0, 100) << shift), position, false);
            _assertUsable(h, time | (PackedEvmPayload.NO_PRICE << shift), position, false);
            for (uint256 negExponent = 9; negExponent <= 16; ++negExponent) {
                uint256 floor = 10 ** (negExponent - 8);
                _assertUsable(h, time | (PackedEvmPayload.lane(negExponent, floor - 1, 100) << shift), position, false);
                _assertUsable(h, time | (PackedEvmPayload.lane(negExponent, floor, 100) << shift), position, true);
            }
        }
    }

    function _assertUsable(PythCompressedOracleHarness h, uint256 word, uint256 position, bool expected) internal {
        assertEq(h.isUsable(word, position), expected, "boundary");
        (uint256 mid, uint256 spread0, uint256 refTime) = h.quote(word, position);
        assertEq(mid != 0 && spread0 != STALL && refTime != 0, expected, "the read agrees");
    }

    /// @dev Each feed of a tuple is judged on its own lane.
    function testFeedUpdatedIsPerFeedWithinATuple() public {
        uint32[] memory ids = _ids(1, 2, 3, 4);
        uint256 noPrice = (uint256(0xFFFFFFFF) << 16) | 100;
        uint256[] memory lanes = new uint256[](4);
        uint256[] memory markers = new uint256[](4);
        (lanes[0], lanes[1], lanes[2], lanes[3]) = (_plainLane(), noPrice, _plainLane(), noPrice);
        _push(_envelope(PackedEvmPayload.build(1, ids, lanes, markers, GOLDEN_TS_US)));
        (lanes[0], lanes[1], lanes[2], lanes[3]) = (_plainLane(), _plainLane(), noPrice, noPrice);
        vm.recordLogs();
        _push(_envelope(PackedEvmPayload.build(1, ids, lanes, markers, GOLDEN_TS_US + 1)));
        bytes32[] memory updated = _updatedFeeds(vm.getRecordedLogs());
        assertEq(updated.length, 3, "usable to usable, halted to usable, usable to halted; not halted to halted");
        assertEq(updated[0], _feedId(ids, 0));
        assertEq(updated[1], _feedId(ids, 1));
        assertEq(updated[2], _feedId(ids, 2));
    }

    // ─── Push ─────────────────────────────────────────────────────────

    /// @dev The oracle pays exactly PythLazer's current fee, which PythLazer's owner sets: a zero fee
    ///      costs nothing (no refund round trip) and a higher one is paid in full.
    function testPaysTheCurrentVerificationFee() public {
        uint256[3] memory fees = [uint256(0), 1, 1 gwei];
        for (uint256 i; i < fees.length; ++i) {
            stdstore.target(address(pythLazer)).sig("verification_fee()").checked_write(fees[i]);
            uint256 balance = address(oracle).balance;
            _push(_envelope(_one(7, _plainLane(), 0, GOLDEN_TS_US + i)));
            assertEq(balance - address(oracle).balance, fees[i], "paid");
            (uint256 mid,,,) = _read(_feedId(_ids(7), 0));
            assertGt(mid, 0, "stored");
        }
    }

    function testEveryPayloadSizeRoundTrips() public {
        uint256[9] memory counts = [uint256(1), 2, 3, 4, 5, 7, 8, 9, 255];
        for (uint256 c; c < counts.length; ++c) {
            uint256 count = counts[c];
            // forge-lint: disable-next-line(unsafe-typecast)
            uint32[] memory ids = PackedEvmPayload.consecutive(uint32(1000 * count), count);
            uint256[] memory lanes = new uint256[](count);
            uint256[] memory markers = new uint256[](count);
            for (uint256 i; i < count; ++i) {
                lanes[i] = PackedEvmPayload.lane(2, 10_000 + i, 100);
            }
            uint256 balance = address(oracle).balance;
            _push(_envelope(PackedEvmPayload.build(1, ids, lanes, markers, GOLDEN_TS_US)));
            assertEq(balance - address(oracle).balance, 1, "one verification fee per envelope");
            for (uint256 b; b < (count + 3) / 4; ++b) {
                uint32[] memory group = PackedEvmPayload.group(ids, b);
                for (uint256 i; i < group.length; ++i) {
                    // forge-lint: disable-next-line(unsafe-typecast)
                    (uint256 mid,,,) = _read(_feedId(group, uint8(i)));
                    assertEq(mid, (10_000 + 4 * b + i) * 1e6);
                }
            }
        }
    }

    function testNotNewerIsSkippedWithoutVerification() public {
        bytes memory env = _envelope(GOLDEN_FIVE_FEEDS);
        _push(env);
        vm.expectCall(address(pythLazer), abi.encodeWithSelector(PythLazer.verifyUpdate.selector), 0);
        _push(env);
    }

    function testOneNewerTupleVerifiesOnceAndWritesOnlyItself() public {
        uint32[] memory ids = PackedEvmPayload.consecutive(1, 8);
        uint32[] memory first = PackedEvmPayload.group(ids, 0);
        _push(_envelope(PackedEvmPayload.uniform(first, PackedEvmPayload.lane(2, 20_000, 100), 0, GOLDEN_TS_US + 1)));

        vm.expectCall(address(pythLazer), abi.encodeWithSelector(PythLazer.verifyUpdate.selector), 1);
        vm.recordLogs();
        _push(_envelope(PackedEvmPayload.uniform(ids, _plainLane(), 0, GOLDEN_TS_US)));
        assertEq(_updatedFeeds(vm.getRecordedLogs()).length, 4, "only the second tuple advances");

        (uint256 mid,,,) = _read(_feedId(first, 0));
        assertEq(mid, 200e8, "the newer stored tuple stands");
        (mid,,,) = _read(_feedId(PackedEvmPayload.group(ids, 1), 0));
        assertEq(mid, 100e8);
    }

    /// @dev Pyth's API refuses a subscription that lists a feed twice, but the format allows it: a tuple
    ///      repeated in one payload is written once, from its first block.
    function testTupleRepeatedInOnePayloadIsWrittenOnce() public {
        uint32[] memory ids = new uint32[](8);
        uint256[] memory lanes = new uint256[](8);
        uint256[] memory markers = new uint256[](8);
        for (uint256 i; i < 8; ++i) {
            // forge-lint: disable-next-line(unsafe-typecast)
            ids[i] = uint32(1 + (i % 4));
            lanes[i] = PackedEvmPayload.lane(2, i < 4 ? 10_000 : 20_000, 100);
        }
        vm.recordLogs();
        _push(_envelope(PackedEvmPayload.build(1, ids, lanes, markers, GOLDEN_TS_US)));
        assertEq(_updatedFeeds(vm.getRecordedLogs()).length, 4);
        (uint256 mid,,,) = _read(_feedId(_ids(1, 2, 3, 4), 0));
        assertEq(mid, 100e8);
    }

    function testOlderUpdateDoesNotOverwrite() public {
        _push(_envelope(_one(7, PackedEvmPayload.lane(2, 20_000, 100), 0, GOLDEN_TS_US)));
        _push(_envelope(_one(7, PackedEvmPayload.lane(2, 30_000, 100), 0, GOLDEN_TS_US - 1)));
        (uint256 mid,,,) = _read(_feedId(_ids(7), 0));
        assertEq(mid, 200e8);

        _push(_envelope(_one(7, PackedEvmPayload.lane(2, 30_000, 100), 0, GOLDEN_TS_US + 1)));
        (mid,,,) = _read(_feedId(_ids(7), 0));
        assertEq(mid, 300e8);
    }

    function testAnyRelayerWritesTheSharedTuple() public {
        _push(_envelope(_one(7, PackedEvmPayload.lane(2, 20_000, 100), 0, GOLDEN_TS_US)));
        vm.prank(makeAddr("another relayer"));
        (bool ok,) =
            address(oracle).call(_envelope(_one(7, PackedEvmPayload.lane(2, 30_000, 100), 0, GOLDEN_TS_US + 1)));
        assertTrue(ok);
        (uint256 mid,,,) = _read(_feedId(_ids(7), 0));
        assertEq(mid, 300e8);
    }

    function testBatchOfEnvelopesOfEverySize() public {
        bytes memory one = _envelope(GOLDEN_ONE_FEED);
        bytes memory four = _envelope(GOLDEN_FOUR_FEEDS);
        bytes memory five = _envelope(GOLDEN_FIVE_FEEDS);
        assertEq(five.length, 71 + 6 + 2 * 48);
        // The repeated envelope is skipped before verification: three verifications for four envelopes.
        vm.expectCall(address(pythLazer), abi.encodeWithSelector(PythLazer.verifyUpdate.selector), 3);
        _push(bytes.concat(one, five, four, one));
        (uint256 mid,,,) = _read(_feedId(_ids(10, 20, 30, 40), 3));
        assertEq(mid, 400e8);
        (mid,,,) = _read(_feedId(_ids(5), 0));
        assertEq(mid, 100e8);
    }

    function testFutureTimestampIsSkippedWithEvent() public {
        uint256 future = (block.timestamp + DRIFT + 1) * 1_000_000;
        bytes32 feedId = _feedId(_ids(7), 0);
        vm.expectEmit(true, false, false, false, address(oracle));
        emit IOffchainOracle.FeedSkippedFutureTimestamp(feedId);
        _push(_envelope(_one(7, _plainLane(), 0, future)));
        oracle.register{value: 1}(feedId, pool, address(factory));
        vm.mockCall(pool, abi.encodeWithSelector(IPool.inSwap.selector), abi.encode(address(this)));
        vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.FeedNotFound.selector, feedId));
        oracle.price(feedId, pool);
    }

    function testBadSignatureReverts() public {
        bytes memory env = _envelope(GOLDEN_FIVE_FEEDS);
        env[env.length - 3] = bytes1(uint8(env[env.length - 3]) ^ 1); // inside the last block's timestamp
        vm.expectRevert(PackedEvmLib.TimestampMismatch.selector);
        _push(env);

        env = _envelope(GOLDEN_ONE_FEED);
        env[80] = bytes1(uint8(env[80]) ^ 1); // inside feed id 1
        vm.expectRevert(bytes("invalid signer"));
        _push(env);
    }

    function testWritesOnlyTheBytesPythLazerVerified() public {
        bytes memory other = GOLDEN_ONE_FEED;
        other[25] = 0x00; // a different price in lane 0
        PythCompressedOracle o = new PythCompressedOracle(address(this), address(new SubstitutingLazer(other)), DRIFT);
        (bool funded,) = address(o).call{value: 1 ether}("");
        require(funded);
        (bool ok, bytes memory err) = address(o).call(_envelope(GOLDEN_ONE_FEED));
        assertFalse(ok);
        assertEq(bytes4(err), PythCompressedOracle.InvalidPayload.selector);
    }

    function testUnfundedOracleCannotVerify() public {
        PythCompressedOracle unfunded = new PythCompressedOracle(address(this), address(pythLazer), DRIFT);
        (bool ok, bytes memory err) = address(unfunded).call(_envelope(GOLDEN_ONE_FEED));
        assertFalse(ok);
        assertEq(err.length, 0, "the value transfer itself fails, before PythLazer runs");
    }

    function testCalldataMustBeWholeEnvelopes() public {
        bytes memory env = _envelope(GOLDEN_FIVE_FEEDS);
        vm.expectRevert(IOffchainOracle.BadCalldataLength.selector);
        _push(bytes.concat(env, hex"00"));

        bytes memory short = new bytes(env.length - 1);
        for (uint256 i; i < short.length; ++i) {
            short[i] = env[i];
        }
        vm.expectRevert(IOffchainOracle.BadCalldataLength.selector);
        _push(short);

        bytes memory header = new bytes(70);
        for (uint256 i; i < header.length; ++i) {
            header[i] = env[i];
        }
        vm.expectRevert(IOffchainOracle.BadCalldataLength.selector);
        _push(header);
    }

    /// @dev A length field that cuts the payload short frames a payload of the wrong size.
    function testEnvelopeLengthMustMatchThePayload() public {
        bytes memory env = _envelope(GOLDEN_ONE_FEED);
        env[70] = bytes1(uint8(env[70]) - 1);
        vm.expectRevert(PackedEvmLib.InvalidLength.selector);
        _push(env);
    }

    /// @dev Pins the storage location documented in docs/pyth-compressed-oracle.md for off-chain
    ///      freshness checks.
    function testDocumentedStorageSlotHoldsTheWord() public {
        _push(_envelope(GOLDEN_FOUR_FEEDS));
        uint256 ids = (uint256(10) << 96) | (uint256(20) << 64) | (uint256(30) << 32) | 40;
        bytes32 tupleKey = keccak256(abi.encode(ids, uint256(4)));
        bytes32 word = vm.load(address(oracle), keccak256(abi.encode(tupleKey, uint256(12))));
        bytes memory golden = GOLDEN_FOUR_FEEDS;
        bytes32 expected;
        assembly {
            expected := mload(add(add(golden, 32), 22))
        }
        assertEq(word, expected);
        assertEq((uint256(word) >> 8) & type(uint56).max, GOLDEN_TS_US);
    }

    // ─── Malformed payloads, each one validly signed ──────────────────

    function _expectInvalid(bytes memory payload, bytes4 error) internal {
        vm.expectRevert(error);
        _push(_envelope(payload));
    }

    function testRejectsWrongMagic() public {
        bytes memory p = GOLDEN_ONE_FEED;
        p[0] = 0x00;
        _expectInvalid(p, PackedEvmLib.InvalidMagic.selector);
    }

    function testRejectsFeedCountThatDoesNotMatchTheLength() public {
        bytes memory p = GOLDEN_ONE_FEED;
        p[5] = 0x00;
        _expectInvalid(p, PackedEvmLib.NoFeeds.selector);
        p[5] = 0x05;
        _expectInvalid(p, PackedEvmLib.InvalidLength.selector);
        p = GOLDEN_FIVE_FEEDS;
        p[5] = 0x04;
        _expectInvalid(p, PackedEvmLib.InvalidLength.selector);
    }

    function testRejectsAnyGroupOutOfOrder() public {
        uint32[] memory ids = PackedEvmPayload.consecutive(1, 6);
        (ids[4], ids[5]) = (6, 5);
        _expectInvalid(
            PackedEvmPayload.uniform(ids, _plainLane(), 0, GOLDEN_TS_US), PythCompressedOracle.InvalidPayload.selector
        );
        (ids[4], ids[5]) = (5, 5);
        _expectInvalid(
            PackedEvmPayload.uniform(ids, _plainLane(), 0, GOLDEN_TS_US), PythCompressedOracle.InvalidPayload.selector
        );
    }

    function testRejectsNonZeroSlotPastCount() public {
        uint256[3] memory offsets = [
            uint256(54 + 7), // feed id slot 1 of the second block
            54 + 16 + 6, // lane slot 1 of the second block
            54 + 47 // the second block's markers: slot 3
        ];
        for (uint256 i; i < offsets.length; ++i) {
            bytes memory p = GOLDEN_FIVE_FEEDS;
            p[offsets[i]] = 0x01;
            _expectInvalid(p, PackedEvmLib.NonZeroPadding.selector);
        }
    }

    function testRejectsBlocksWithDifferentTimestamps() public {
        bytes memory p = GOLDEN_FIVE_FEEDS;
        p[54 + 16 + 30] = bytes1(uint8(p[54 + 16 + 30]) ^ 1); // the second block's timestamp
        _expectInvalid(p, PackedEvmLib.TimestampMismatch.selector);
    }

    // ─── Feed ids ─────────────────────────────────────────────────────

    function testFeedIdLayout() public view {
        bytes32 id = oracle.feedIdOf(_ids(10, 20, 30, 40), 2);
        assertEq(
            id,
            bytes32(
                (uint256(1) << 248) | (uint256(10) << 216) | (uint256(20) << 184) | (uint256(30) << 152)
                    | (uint256(40) << 120) | (uint256(4) << 112) | 2
            )
        );
    }

    function testFeedIdOfRejectsNonCanonicalTuples() public {
        vm.expectRevert(PythCompressedOracle.InvalidTuple.selector);
        oracle.feedIdOf(new uint32[](0), 0);
        vm.expectRevert(PythCompressedOracle.InvalidTuple.selector);
        oracle.feedIdOf(new uint32[](5), 0);
        vm.expectRevert(PythCompressedOracle.InvalidTuple.selector);
        oracle.feedIdOf(_ids(1), 1);
        vm.expectRevert(PythCompressedOracle.InvalidTuple.selector);
        oracle.feedIdOf(_ids(40, 30, 20, 10), 0);
    }

    function testMalformedFeedIdsAreNotFound() public {
        _push(_envelope(GOLDEN_FOUR_FEEDS));
        bytes32 good = _feedId(_ids(10, 20, 30, 40), 0);
        bytes32[4] memory bad = [
            bytes32(uint256(good) ^ (uint256(3) << 248)), // version byte
            bytes32(uint256(good) | (uint256(1) << 50)), // reserved bytes
            bytes32(uint256(good) | 4), // position past the count
            bytes32(uint256(good) ^ (uint256(10 ^ 25) << 216)) // ids no longer ascending
        ];
        vm.mockCall(pool, abi.encodeWithSelector(IPool.inSwap.selector), abi.encode(address(this)));
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.FeedNotFound.selector, bad[i]));
            oracle.price(bad[i], pool);
        }
    }

    // ─── Read access, inherited from the providers layer ──────────────

    function testReadAccessParity() public {
        _push(_envelope(GOLDEN_ONE_FEED));
        bytes32 feedId = _feedId(_ids(1), 0);

        vm.expectRevert(OracleBase.ReadDisabled.selector);
        oracle.getOracleData(feedId);

        vm.mockCall(pool, abi.encodeWithSelector(IPool.inSwap.selector), abi.encode(address(this)));
        vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.NotRegistered.selector, feedId, pool));
        oracle.price(feedId, pool);

        vm.expectRevert(abi.encodeWithSelector(IOffchainOracle.NotWhitelisted.selector, address(this)));
        oracle.integratorPrice(feedId);
        oracle.addIntegrator(address(this));
        (uint256 mid,,,) = oracle.integratorPrice(feedId);
        assertEq(mid, 6_713_436_300_000);
    }

    // ─── End to end: pool → PriceProvider → oracle ────────────────────

    function _quotingPool(bytes32 feedId) internal returns (MockPool p) {
        PriceProvider provider =
            new PriceProvider(address(this), address(oracle), feedId, 0, 60, address(1), address(2));
        p = new MockPool(address(provider));
        factory.setPool(address(p), true);
        oracle.register{value: 1}(feedId, address(p), address(factory));
    }

    function testPriceProviderQuotesOffThePackedLane() public {
        _push(_envelope(GOLDEN_FOUR_FEEDS));
        uint32[] memory ids = _ids(10, 20, 30, 40);

        (uint128 bid, uint128 ask, uint128 ref) = _quotingPool(_feedId(ids, 1)).getQuote();
        assertGt(bid, 0);
        assertLt(bid, ask);
        assertLe(ref, ask);

        // Feed 30's age is unbounded: the provider halts although the price is there.
        MockPool stalled = _quotingPool(_feedId(ids, 2));
        vm.expectRevert(PriceProvider.FeedStalled.selector);
        stalled.getQuote();
    }
}
