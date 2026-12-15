// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @dev Builds `PackedEvm` payloads for tests: magic, channel, feed count, then one 48-byte block per
///      four feeds — four uint32 ids, then the word: four 48-bit lanes, the uint56 µs timestamp and one
///      byte of four 2-bit staleness markers, the first lane's in the top bits. Slots past the feed
///      count are zero, as Pyth writes them.
library PackedEvmPayload {
    uint32 internal constant MAGIC = 0x4345564d; // "CEVM"

    /// @dev Staleness markers.
    uint256 internal constant AT_PAYLOAD_TIME = 0;
    uint256 internal constant WITHIN_ONE_SECOND = 1;
    uint256 internal constant WITHIN_FIVE_SECONDS = 2;
    uint256 internal constant UNBOUNDED = 3;

    /// @dev A lane whose price is unavailable, with its confidence bits set as Pyth sets them.
    uint256 internal constant NO_PRICE = 0xFFFFFFFFFFFF;
    uint256 internal constant NO_CONFIDENCE = 0xFFFF;

    function lane(uint256 negExponent, uint256 mantissa, uint256 confidence) internal pure returns (uint256) {
        return (negExponent << 43) | (mantissa << 16) | confidence;
    }

    function build(
        uint8 channel,
        uint32[] memory ids,
        uint256[] memory lanes,
        uint256[] memory markers,
        uint256 timestampUs
    ) internal pure returns (bytes memory payload) {
        // forge-lint: disable-next-line(unsafe-typecast)
        payload = abi.encodePacked(MAGIC, channel, uint8(ids.length));
        for (uint256 start; start < ids.length; start += 4) {
            bytes memory idBytes;
            bytes memory laneBytes;
            uint256 markerByte;
            for (uint256 i; i < 4; ++i) {
                bool active = start + i < ids.length;
                idBytes = bytes.concat(idBytes, abi.encodePacked(active ? ids[start + i] : uint32(0)));
                // forge-lint: disable-next-line(unsafe-typecast)
                laneBytes = bytes.concat(laneBytes, abi.encodePacked(uint48(active ? lanes[start + i] : 0)));
                markerByte = (markerByte << 2) | (active ? markers[start + i] : 0);
            }
            // forge-lint: disable-next-line(unsafe-typecast)
            payload =
                bytes.concat(payload, idBytes, laneBytes, abi.encodePacked(uint56(timestampUs), uint8(markerByte)));
        }
    }

    /// @dev Channel 1, every feed with the same lane and marker.
    function uniform(uint32[] memory ids, uint256 lane_, uint256 marker, uint256 timestampUs)
        internal
        pure
        returns (bytes memory)
    {
        uint256[] memory lanes = new uint256[](ids.length);
        uint256[] memory markers = new uint256[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            lanes[i] = lane_;
            markers[i] = marker;
        }
        return build(1, ids, lanes, markers, timestampUs);
    }

    /// @dev Ids `first`, `first + 1`, … — every group of four ascending.
    function consecutive(uint32 first, uint256 count) internal pure returns (uint32[] memory ids) {
        ids = new uint32[](count);
        for (uint256 i; i < count; ++i) {
            // forge-lint: disable-next-line(unsafe-typecast)
            ids[i] = first + uint32(i);
        }
    }

    /// @dev Up to four ids of one group, for `feedIdOf`.
    function group(uint32[] memory ids, uint256 b) internal pure returns (uint32[] memory out) {
        uint256 n = ids.length - 4 * b;
        if (n > 4) n = 4;
        out = new uint32[](n);
        for (uint256 i; i < n; ++i) {
            out[i] = ids[4 * b + i];
        }
    }
}
