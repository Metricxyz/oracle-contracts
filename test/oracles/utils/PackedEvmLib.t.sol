// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {PackedEvmLib} from "../../../contracts/oracles/utils/PackedEvmLib.sol";
import {PackedEvmPayload} from "../../utils/PackedEvmPayload.sol";

/// @dev One decoded feed, for comparing the memory and calldata paths.
struct Feed {
    uint32 id;
    bool hasPrice;
    uint8 negExponent;
    uint32 mantissa;
    bool confidenceAvailable;
    uint16 confidence;
    uint8 marker;
}

/// @dev Runs the library on calldata and on memory.
contract PackedEvmLibHarness {
    function validateMemory(bytes memory payload) external pure returns (uint8, uint8, uint64) {
        return PackedEvmLib.validate(payload);
    }

    function validateCalldata(bytes calldata payload) external pure returns (uint8, uint8, uint64) {
        return PackedEvmLib.validateCalldata(payload);
    }

    function getBlockMemory(bytes memory payload, uint256 index) external pure returns (uint128, uint256, uint256) {
        return PackedEvmLib.getBlock(payload, index);
    }

    function getBlockCalldata(bytes calldata payload, uint256 index) external pure returns (uint128, uint256, uint256) {
        return PackedEvmLib.getBlockCalldata(payload, index);
    }

    /// @dev The calldata path on a prefix of `payload`, so the bytes past the slice are not zero.
    function getBlockCalldataPrefix(bytes calldata payload, uint256 length, uint256 index)
        external
        pure
        returns (uint128, uint256, uint256)
    {
        return PackedEvmLib.getBlockCalldata(payload[:length], index);
    }

    function decodeMemory(bytes memory payload) external pure returns (Feed[] memory feeds) {
        (, uint8 numFeeds,) = PackedEvmLib.validate(payload);
        feeds = new Feed[](numFeeds);
        for (uint256 b; b < PackedEvmLib.numBlocks(numFeeds); ++b) {
            (uint128 ids, uint256 word, uint256 count) = PackedEvmLib.getBlock(payload, b);
            _decode(feeds, b, ids, word, count);
        }
    }

    function decodeCalldata(bytes calldata payload) external pure returns (Feed[] memory feeds) {
        (, uint8 numFeeds,) = PackedEvmLib.validateCalldata(payload);
        feeds = new Feed[](numFeeds);
        for (uint256 b; b < PackedEvmLib.numBlocks(numFeeds); ++b) {
            (uint128 ids, uint256 word, uint256 count) = PackedEvmLib.getBlockCalldata(payload, b);
            _decode(feeds, b, ids, word, count);
        }
    }

    function _decode(Feed[] memory feeds, uint256 b, uint128 ids, uint256 word, uint256 count) private pure {
        for (uint256 slot; slot < count; ++slot) {
            uint48 lane = PackedEvmLib.blockLane(word, slot);
            (bool available, uint16 confidence) = PackedEvmLib.laneConfidence(lane);
            feeds[4 * b + slot] = Feed({
                id: PackedEvmLib.blockFeedId(ids, slot),
                hasPrice: PackedEvmLib.laneHasPrice(lane),
                negExponent: PackedEvmLib.laneNegExponent(lane),
                mantissa: PackedEvmLib.laneMantissa(lane),
                confidenceAvailable: available,
                confidence: confidence,
                marker: PackedEvmLib.blockStalenessMarker(word, slot)
            });
        }
    }
}

contract PackedEvmLibTest is Test {
    PackedEvmLibHarness h;

    /// @dev Pyth's golden vectors, pyth-network/pyth-lazer-public@294c2e5,
    ///      sdk/rust/protocol/src/payload/packed_evm/mod.rs. Payload time 1771339368200000 µs.
    bytes constant GOLDEN_ONE_FEED =
        hex"4345564d0101000000010000000000000000000000001c00639b002b000000000000000000000000000000000000064b0615d1774000";
    bytes constant GOLDEN_FOUR_FEEDS =
        hex"4345564d02040000000a000000140000001e0000002810002710006410004e20003210007530002110009c400019064b0615d177401e";
    bytes constant GOLDEN_FIVE_FEEDS =
        hex"4345564d0105000000010000000200000003000000041c00639b002b1000271000641c00639b002b1c00639b002b064b0615d177400c00000005000000000000000000000000100027100064000000000000000000000000000000000000064b0615d1774000";
    uint64 constant TS = 1_771_339_368_200_000;

    function setUp() public {
        h = new PackedEvmLibHarness();
    }

    function _decode(bytes memory payload) internal view returns (Feed[] memory feeds) {
        feeds = h.decodeCalldata(payload);
        Feed[] memory fromMemory = h.decodeMemory(payload);
        assertEq(keccak256(abi.encode(feeds)), keccak256(abi.encode(fromMemory)), "calldata and memory agree");
    }

    function _header(bytes memory payload) internal view returns (uint8 channel, uint8 numFeeds, uint64 ts) {
        (channel, numFeeds, ts) = h.validateCalldata(payload);
        (uint8 c, uint8 n, uint64 t) = h.validateMemory(payload);
        assertEq(abi.encode(channel, numFeeds, ts), abi.encode(c, n, t), "calldata and memory agree");
    }

    // ─── Golden vectors ───────────────────────────────────────────────

    function testGoldenOneFeed() public view {
        (uint8 channel, uint8 numFeeds, uint64 ts) = _header(GOLDEN_ONE_FEED);
        assertEq(channel, 1);
        assertEq(numFeeds, 1);
        assertEq(ts, TS);
        Feed memory f = _decode(GOLDEN_ONE_FEED)[0];
        assertEq(f.id, 1);
        assertTrue(f.hasPrice);
        assertEq(f.negExponent, 3);
        assertEq(f.mantissa, 67_134_363);
        assertTrue(f.confidenceAvailable);
        assertEq(f.confidence, 43);
        assertEq(f.marker, PackedEvmLib.MARKER_ZERO);
    }

    function testGoldenFourFeeds() public view {
        (uint8 channel, uint8 numFeeds,) = _header(GOLDEN_FOUR_FEEDS);
        assertEq(channel, 2);
        assertEq(numFeeds, 4);
        Feed[] memory feeds = _decode(GOLDEN_FOUR_FEEDS);
        uint16[4] memory confidences = [uint16(100), 50, 33, 25];
        uint8[4] memory markers = [uint8(0), 1, 3, 2];
        for (uint256 i; i < 4; ++i) {
            assertEq(feeds[i].id, 10 * (i + 1));
            assertTrue(feeds[i].hasPrice, "a stale feed keeps its price");
            assertEq(feeds[i].negExponent, 2);
            assertEq(feeds[i].mantissa, 10_000 * (i + 1));
            assertEq(feeds[i].confidence, confidences[i]);
            assertEq(feeds[i].marker, markers[i]);
        }
    }

    function testGoldenFiveFeeds() public view {
        (, uint8 numFeeds, uint64 ts) = _header(GOLDEN_FIVE_FEEDS);
        assertEq(numFeeds, 5);
        assertEq(PackedEvmLib.numBlocks(numFeeds), 2);
        (uint128 ids, uint256 word, uint256 count) = h.getBlockCalldata(GOLDEN_FIVE_FEEDS, 1);
        assertEq(count, 1);
        assertEq(PackedEvmLib.blockFeedId(ids, 0), 5);
        assertEq(PackedEvmLib.blockTimestampUs(word), ts, "every block repeats the timestamp");
        Feed[] memory feeds = _decode(GOLDEN_FIVE_FEEDS);
        assertEq(feeds[2].marker, PackedEvmLib.MARKER_MORE_THAN_FIVE_SECONDS);
        assertEq(feeds[2].mantissa, 67_134_363);
        assertEq(feeds[4].mantissa, 10_000);
    }

    // ─── Round trip against the test builder ──────────────────────────

    function testFuzzDecodesWhatWasBuilt(uint256 seed, uint8 countSeed) public view {
        uint256 count = bound(countSeed, 1, 13);
        uint32[] memory ids = new uint32[](count);
        uint256[] memory lanes = new uint256[](count);
        uint256[] memory markers = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            // Any order, repeats allowed: grouping and order are the consumer's business.
            ids[i] = uint32(uint256(keccak256(abi.encode(seed, i, "id"))));
            lanes[i] = uint48(uint256(keccak256(abi.encode(seed, i, "lane"))));
            markers[i] = uint256(keccak256(abi.encode(seed, i, "marker"))) & 3;
        }
        uint64 ts = uint64(bound(seed, 1, type(uint56).max));
        bytes memory payload = PackedEvmPayload.build(7, ids, lanes, markers, ts);
        (uint8 channel, uint8 numFeeds, uint64 decodedTs) = _header(payload);
        assertEq(channel, 7);
        assertEq(numFeeds, count);
        assertEq(decodedTs, ts);
        Feed[] memory feeds = _decode(payload);
        for (uint256 i; i < count; ++i) {
            uint48 lane = uint48(lanes[i]);
            assertEq(feeds[i].id, ids[i]);
            assertEq(feeds[i].hasPrice, lane >> 16 != 0xFFFFFFFF);
            assertEq(feeds[i].negExponent, lane >> 43);
            assertEq(feeds[i].mantissa, (lane >> 16) & 0x7FFFFFF);
            assertEq(feeds[i].confidenceAvailable, uint16(lane) != 0xFFFF);
            assertEq(feeds[i].confidence, uint16(lane) == 0xFFFF ? 0 : uint16(lane));
            assertEq(feeds[i].marker, markers[i]);
        }
    }

    // ─── Malformed payloads, each through both paths ──────────────────

    function _expectBoth(bytes memory payload, bytes4 error) internal {
        vm.expectRevert(error);
        h.validateCalldata(payload);
        vm.expectRevert(error);
        h.validateMemory(payload);
    }

    function testRejectsShortPayloads() public {
        _expectBoth(hex"4345564d01", PackedEvmLib.InvalidLength.selector);
        _expectBoth(hex"", PackedEvmLib.InvalidLength.selector);
    }

    function testRejectsWrongMagic() public {
        bytes memory p = GOLDEN_ONE_FEED;
        p[3] = 0x4e;
        _expectBoth(p, PackedEvmLib.InvalidMagic.selector);
    }

    /// @dev Pyth's reference deserializer rejects the legacy "PEVM" magic, so the library does too.
    function testRejectsLegacyMagic() public {
        bytes memory p = GOLDEN_ONE_FEED;
        p[0] = 0x50;
        _expectBoth(p, PackedEvmLib.InvalidMagic.selector);
    }

    function testRejectsZeroFeeds() public {
        _expectBoth(hex"4345564d0100", PackedEvmLib.NoFeeds.selector);
    }

    function testRejectsAnyOtherLength() public {
        _expectBoth(bytes.concat(GOLDEN_ONE_FEED, hex"00"), PackedEvmLib.InvalidLength.selector);
        bytes memory p = GOLDEN_FIVE_FEEDS;
        p[5] = 0x09; // three blocks announced, two present
        _expectBoth(p, PackedEvmLib.InvalidLength.selector);
        p[5] = 0x04; // one block announced, two present
        _expectBoth(p, PackedEvmLib.InvalidLength.selector);
    }

    function testRejectsEveryNonZeroPaddingBit() public {
        // GOLDEN_FIVE_FEEDS' second block holds one feed: ids, lanes and markers of slots 1..3 are padding.
        uint256 start = 54;
        for (uint256 slot = 1; slot < 4; ++slot) {
            for (uint256 bit; bit < 32; ++bit) {
                _flipAndExpect(start + 4 * slot + bit / 8, bit % 8, PackedEvmLib.NonZeroPadding.selector);
            }
            for (uint256 bit; bit < 48; ++bit) {
                _flipAndExpect(start + 16 + 6 * slot + bit / 8, bit % 8, PackedEvmLib.NonZeroPadding.selector);
            }
            for (uint256 bit = 6 - 2 * slot; bit < 8 - 2 * slot; ++bit) {
                _flipAndExpect(start + 47, bit, PackedEvmLib.NonZeroPadding.selector);
            }
        }
    }

    function testRejectsBlocksWithDifferentTimestamps() public {
        for (uint256 bit; bit < 56; ++bit) {
            _flipAndExpect(54 + 16 + 24 + bit / 8, bit % 8, PackedEvmLib.TimestampMismatch.selector);
        }
    }

    function _flipAndExpect(uint256 at, uint256 bit, bytes4 error) internal {
        bytes memory p = GOLDEN_FIVE_FEEDS;
        p[at] = bytes1(uint8(p[at]) ^ uint8(1 << bit));
        _expectBoth(p, error);
    }

    function _expectBlockOutOfRange(bytes memory payload, uint256 index) internal {
        vm.expectRevert(PackedEvmLib.BlockOutOfRange.selector);
        h.getBlockCalldata(payload, index);
        vm.expectRevert(PackedEvmLib.BlockOutOfRange.selector);
        h.getBlockMemory(payload, index);
    }

    function testGetBlockIsBoundsChecked() public {
        _expectBlockOutOfRange(GOLDEN_FIVE_FEEDS, 2);
        _expectBlockOutOfRange(GOLDEN_FIVE_FEEDS, type(uint256).max);
        // A count that announces more blocks than the bytes hold is caught on the bytes.
        bytes memory p = GOLDEN_FIVE_FEEDS;
        p[5] = 0x09;
        _expectBlockOutOfRange(p, 2);
    }

    function testGetBlockOnShortAndTruncatedPayloads() public {
        _expectBlockOutOfRange(hex"", 0);
        _expectBlockOutOfRange(hex"4345564d0105", 0);
        bytes memory full = GOLDEN_FIVE_FEEDS;
        bytes memory truncated = new bytes(full.length - 1);
        for (uint256 i; i < truncated.length; ++i) {
            truncated[i] = full[i];
        }
        _expectBlockOutOfRange(truncated, 1);
        // In calldata the byte past the slice is the real last byte, not zero padding.
        vm.expectRevert(PackedEvmLib.BlockOutOfRange.selector);
        h.getBlockCalldataPrefix(full, full.length - 1, 1);
        (, uint256 word,) = h.getBlockCalldataPrefix(full, full.length, 1);
        assertEq(PackedEvmLib.blockTimestampUs(word), TS);
    }

    // ─── Lane and marker accessors ────────────────────────────────────

    function _lane(uint256 negExponent, uint256 mantissa, uint256 confidence) internal pure returns (uint48) {
        return uint48(PackedEvmPayload.lane(negExponent, mantissa, confidence));
    }

    function testLanePriceIsDecimalAndFloored() public pure {
        assertEq(PackedEvmLib.lanePrice(_lane(0, 5, 0), 8), 5e8, "5 x 10^0");
        assertEq(PackedEvmLib.lanePrice(_lane(8, 123, 0), 8), 123, "8 decimals already");
        assertEq(PackedEvmLib.lanePrice(_lane(12, 12_345_678, 0), 8), 1234, "floored to 8 decimals");
        assertEq(PackedEvmLib.lanePrice(_lane(31, 0x7FFFFFE, 0), 8), 0, "below 1e-8");
        assertEq(PackedEvmLib.lanePrice(_lane(0, 0x7FFFFFF, 0), 8), 0x7FFFFFF * 1e8, "largest value");
        assertEq(PackedEvmLib.lanePrice(_lane(3, 67_134_363, 0), 18), 67_134_363e15, "any decimals");
    }

    function testLaneHasPriceOnlyWithoutTheSentinel() public pure {
        assertFalse(PackedEvmLib.laneHasPrice(type(uint48).max));
        assertFalse(PackedEvmLib.laneHasPrice(uint48(0xFFFFFFFF << 16 | 43)), "a confidence does not make a price");
        assertTrue(PackedEvmLib.laneHasPrice(_lane(31, 0x7FFFFFE, 0xFFFF)), "one bit short of the sentinel");
        assertTrue(PackedEvmLib.laneHasPrice(0), "a zero price is still a price");
    }

    function testLaneConfidence() public pure {
        (bool available, uint16 confidence) = PackedEvmLib.laneConfidence(_lane(2, 10_000, 0xFFFF));
        assertFalse(available);
        assertEq(confidence, 0);
        (available, confidence) = PackedEvmLib.laneConfidence(_lane(2, 10_000, 65_534));
        assertTrue(available);
        assertEq(confidence, 65_534);
        (available, confidence) = PackedEvmLib.laneConfidence(_lane(2, 10_000, 0));
        assertTrue(available);
        assertEq(confidence, 0);
    }

    function testMarkerMaxAge() public pure {
        uint64[3] memory ages = [uint64(0), 1_000_000, 5_000_000];
        for (uint8 marker; marker < 3; ++marker) {
            (bool bounded, uint64 maxAgeUs) = PackedEvmLib.markerMaxAgeUs(marker);
            assertTrue(bounded);
            assertEq(maxAgeUs, ages[marker]);
        }
        (bool unbounded,) = PackedEvmLib.markerMaxAgeUs(PackedEvmLib.MARKER_MORE_THAN_FIVE_SECONDS);
        assertFalse(unbounded);
    }
}
