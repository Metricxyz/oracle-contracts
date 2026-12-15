// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {PythLazer} from "pyth-lazer-sdk/PythLazer.sol";

import {IPool} from "../../interfaces/IPoolFactory.sol";

import {OracleBase} from "./OracleBase.sol";
import {PackedEvmLib} from "../utils/PackedEvmLib.sol";

/// @notice Pyth Lazer oracle for the `PackedEvm` payload: up to 255 feeds that Pyth signs together, in
///         groups of four, each group stored in a single storage word. `PackedEvmLib` decodes and
///         checks the format, exactly as Pyth's reference deserializer does; Pyth's golden vectors
///         are the cross-language contract both are tested against.
///
///         Identity. A tuple is one group of 1..4 feed ids, strictly ascending. The same ids are the
///         same tuple for every relayer and every reader, so one signed update serves all of them.
///         There is no creator, no namespace, no slot number and no registration: any relayer can
///         submit any signed update, and a feed exists once its tuple has been written. Pyth groups
///         the feeds of a subscription in the order they were subscribed, four at a time, so a relayer
///         subscribes in sorted groups; a payload with any group out of order is rejected whole.
///
///         Trust. Every write is a payload signed by a Pyth Lazer trusted signer and verified through
///         Pyth's own `PythLazer.verifyUpdate`. Bytes read before verification only decide whether
///         to skip; nothing unverified is stored or emitted.
///
///         Push. Calldata is one or more signed EVM envelopes, concatenated as Pyth delivers them:
///         71 bytes of envelope header — the last two of them the payload length — then the payload.
///         Per envelope, the signature is checked once, and only if at least one tuple in it is newer
///         than the stored word, so racing relayers that lose pay no verification. Each tuple is then
///         written only if it is newer. The contract pays Pyth's verification fee from its own
///         balance and must stay funded.
///
///         Storage. Each block's 32-byte word is stored as it is, keyed by its tuple: four 48-bit
///         lanes (price and confidence), the payload time in microseconds, four staleness markers.
///         Lanes are decoded on read; see `PackedEvmLib` for the layout. `price` and
///         `integratorPrice` override `OracleBase`'s only to read a feed from its tuple's word; the
///         gate in them is the base's, check for check and in the same order. The base's per-feed
///         `oracleData` stays empty.
///
///         Reads. `price(feedId, pool)` returns:
///         - mid: the price at 8 decimals, floored;
///         - spread0: the confidence plus one unit, so the rounding never narrows it, see `_load`;
///         - spread1: always `STALL_SPREAD`, the format carries no second spread;
///         - refTime: the payload time in seconds, floored, minus the most its marker allows, never
///           below 0.
///
///         Stall rules, all fail-closed:
///         - no price → mid 0, spread0 = STALL_SPREAD;
///         - confidence 0xFFFF → spread0 = STALL_SPREAD, providers halt rather than size a band they
///           cannot bound; the price stays readable;
///         - marker 3 → refTime 0: the age has no bound, so every staleness check fails.
///
///         Events. A tuple write emits `FeedUpdated` for each of its feeds whose quote is usable
///         after the write or was usable before it — usable meaning the read returns mid != 0,
///         spread0 != STALL_SPREAD and refTime != 0, before any provider's own limits. This covers
///         a feed going into a halt as well as out of one, so a block builder can order either ahead
///         of the swaps reading the feed. A write between two halted states emits nothing: every
///         reader halts in either order. The event marks an ordering dependency; it does not attest
///         that the new quote is usable or fresh.
contract PythCompressedOracle is OracleBase {
    using EnumerableSet for EnumerableSet.AddressSet;

    string public constant version = "1.0.0";
    /// @notice Oracle family discriminator for off-chain introspection.
    string public constant kind = "pyth-compressed";

    PythLazer public immutable pythLazer;

    /// @dev Paid from the contract balance on every verified envelope. PythLazer has no fee setter,
    ///      so its fee can only change through an implementation upgrade; if it ever exceeds this,
    ///      pushes revert until the oracle is redeployed.
    uint256 internal constant PYTH_VERIFICATION_FEE = 1 wei;

    uint256 internal constant ENVELOPE_HEADER_SIZE = 71;
    /// @notice Feeds in one tuple: one block of the payload.
    uint256 public constant MAX_FEEDS = 4;
    /// @notice First byte of every feed id this oracle issues.
    uint8 public constant FEED_ID_VERSION = 1;
    /// @dev feed id bits [111:8] — bytes 18..30 — must be zero.
    uint256 internal constant FEED_ID_RESERVED_MASK = (uint256(1) << 104) - 1;

    /// @dev tuple key => the last verified word. The key is a hash of (ids, count); see `_tupleKey`.
    mapping(bytes32 => uint256) internal words;

    /// @notice A payload holding a group of ids that is not strictly ascending, or one other than the
    ///         bytes PythLazer reports it verified. A payload that is not well-formed reverts with
    ///         `PackedEvmLib`'s errors.
    error InvalidPayload();
    /// @notice Ids passed to `feedIdOf` that are not 1..4 strictly ascending ids, or a position past them.
    error InvalidTuple();

    constructor(address _owner, address _pythLazer, uint256 maxTimeDrift) OracleBase(_owner, maxTimeDrift) {
        pythLazer = PythLazer(_pythLazer);
    }

    /*
     *
     * Feed ids
     *
     */

    /// @notice The feed id of the feed at `position` in the tuple `feedIds`.
    /// @param feedIds  The tuple, 1..4 Pyth Lazer ids, strictly ascending — one block of a payload.
    /// @param position Index of the feed inside `feedIds`.
    /// @dev Layout: byte 0 `FEED_ID_VERSION` | bytes 1..16 the four ids, zero past the count | byte 17
    ///      the count | bytes 18..30 zero | byte 31 the position. Exactly one id reads each feed.
    function feedIdOf(uint32[] calldata feedIds, uint8 position) external pure returns (bytes32) {
        uint256 count = feedIds.length;
        require(count != 0 && count <= MAX_FEEDS && position < count, InvalidTuple());
        uint256 ids;
        for (uint256 i; i < count; ++i) {
            ids |= uint256(feedIds[i]) << (96 - 32 * i);
        }
        require(_isCanonical(ids, count), InvalidTuple());
        return _feedId(ids, count, position);
    }

    function _feedId(uint256 ids, uint256 count, uint256 position) internal pure returns (bytes32) {
        return bytes32((uint256(FEED_ID_VERSION) << 248) | (ids << 120) | (count << 112) | position);
    }

    /// @dev Decodes a feed id. Returns ok = false for any id this oracle never issues. Ids are not
    ///      re-checked for order here: pushes only ever write canonical tuples, so a non-canonical
    ///      tuple's key is never written and its feeds read as `FeedNotFound` anyway. The version
    ///      byte and the reserved bytes are checked, because they are not part of the key: without
    ///      those checks one feed would answer to many ids, each with its own unset price guard.
    function _decodeFeedId(bytes32 feedId) internal pure returns (bool ok, bytes32 key, uint256 position) {
        uint256 raw = uint256(feedId);
        uint256 count = (raw >> 112) & 0xFF;
        position = raw & 0xFF;
        if (
            raw >> 248 != FEED_ID_VERSION || (raw >> 8) & FEED_ID_RESERVED_MASK != 0 || count > MAX_FEEDS
                || position >= count
        ) {
            return (false, bytes32(0), 0);
        }
        return (true, _tupleKey((raw >> 120) & type(uint128).max, count), position);
    }

    /// @dev `ids` holds four uint32 slots, slot 0 in the top 32 bits. Canonical: the first `count`
    ///      slots strictly ascending, the rest zero. `count` must already be in 1..4.
    function _isCanonical(uint256 ids, uint256 count) internal pure returns (bool) {
        uint256 previous = ids >> 96;
        for (uint256 i = 1; i < MAX_FEEDS; ++i) {
            uint256 id = (ids >> (96 - 32 * i)) & 0xFFFFFFFF;
            if (i < count) {
                if (id <= previous) return false;
                previous = id;
            } else if (id != 0) {
                return false;
            }
        }
        return true;
    }

    function _tupleKey(uint256 ids, uint256 count) internal pure returns (bytes32 key) {
        assembly ("memory-safe") {
            mstore(0x00, ids)
            mstore(0x20, count)
            key := keccak256(0x00, 0x40)
        }
    }

    /*
     *
     * Push
     *
     */

    /// calldata: one or more signed `PackedEvm` envelopes, concatenated. No prefix: the first four
    /// bytes are always the envelope magic 0x2a22999a, which no function here uses as a selector.
    fallback() external payable override {
        uint256 length = msg.data.length;
        require(length != 0, BadCalldataLength());
        uint256 offset;
        while (offset < length) {
            require(length - offset >= ENVELOPE_HEADER_SIZE, BadCalldataLength());
            uint256 payloadLength;
            assembly ("memory-safe") {
                payloadLength := shr(240, calldataload(add(offset, 69)))
            }
            uint256 end = offset + ENVELOPE_HEADER_SIZE + payloadLength;
            require(end <= length, BadCalldataLength());
            _push(msg.data[offset:end]);
            offset = end;
        }
    }

    /// @dev Accepts verification-fee funding and PythLazer's refund of any overpayment. Kept empty:
    ///      the refund arrives through `transfer` with a 2300-gas stipend.
    receive() external payable override {}

    function _push(bytes calldata envelope) internal {
        bytes calldata payload = envelope[ENVELOPE_HEADER_SIZE:];
        (uint256 blocks, uint64 timestampUs, bool newer) = _scan(payload);
        // Skip before verifying: tuples that are not newer cannot be written, whoever signed them.
        if (!newer) return;

        (bytes memory verified,) = pythLazer.verifyUpdate{value: PYTH_VERIFICATION_FEE}(envelope);
        // PythLazer returns the slice it verified. Holding it to the bytes parsed above keeps every
        // write on verified data, whatever a future PythLazer implementation returns.
        require(keccak256(verified) == keccak256(payload), InvalidPayload());

        bool future = timestampUs / 1_000_000 > block.timestamp + MAX_TIME_DRIFT;
        for (uint256 b; b < blocks; ++b) {
            (uint128 ids, uint256 word, uint256 count) = PackedEvmLib.getBlockCalldata(payload, b);
            bytes32 key = _tupleKey(ids, count);
            uint256 previous = words[key];
            // Re-read per block: a tuple repeated in one payload is written once.
            if (timestampUs <= PackedEvmLib.blockTimestampUs(previous)) continue;
            if (future) {
                for (uint256 i; i < count; ++i) {
                    emit FeedSkippedFutureTimestamp(_feedId(ids, count, i));
                }
                continue;
            }
            words[key] = word;
            for (uint256 i; i < count; ++i) {
                if (_isUsable(word, i) || _isUsable(previous, i)) emit FeedUpdated(_feedId(ids, count, i));
            }
        }
    }

    /// @dev Checks the payload — `PackedEvmLib`'s format checks plus this oracle's own rule, each
    ///      group's ids strictly ascending — and reports whether any tuple is newer than its stored
    ///      word. Runs on unverified bytes; verification afterwards proves they are the bytes Pyth signed.
    function _scan(bytes calldata payload) internal view returns (uint256 blocks, uint64 timestampUs, bool newer) {
        uint8 numFeeds;
        (, numFeeds, timestampUs) = PackedEvmLib.parseHeaderCalldata(payload);
        blocks = PackedEvmLib.numBlocks(numFeeds);
        for (uint256 b; b < blocks; ++b) {
            (uint128 ids, uint256 word, uint256 count) = PackedEvmLib.getBlockCalldata(payload, b);
            PackedEvmLib.checkBlock(ids, word, count, timestampUs);
            require(_isCanonical(ids, count), InvalidPayload());
            if (!newer && timestampUs > PackedEvmLib.blockTimestampUs(words[_tupleKey(ids, count)])) newer = true;
        }
    }

    /*
     *
     * Read
     *
     */

    /// @notice `OracleBase.price`, reading the feed from its tuple's word. Same gate, same order of
    ///         errors: `FeedNotFound`, the caller's blacklist, then the pool.
    function price(bytes32 feedId, address pool)
        external
        override
        returns (uint256 mid, uint256 spread, uint16 spread1, uint256 refTime)
    {
        bool exists;
        (exists, mid, spread, spread1, refTime) = _load(feedId);
        require(exists, FeedNotFound(feedId));
        require(!blacklisted[msg.sender], Blacklisted(msg.sender));
        if (tx.origin != address(0)) {
            require(pool != address(0) && IPool(pool).inSwap() == msg.sender, InvalidInSwap());
            require(!blacklisted[pool], Blacklisted(pool));
            require(registeredPool[feedId][pool], NotRegistered(feedId, pool));
        }
        emit PriceRead(pool, feedId);
    }

    /// @notice `OracleBase.integratorPrice`, reading the feed from its tuple's word. Same gate, same
    ///         order of errors: `FeedNotFound`, the caller's blacklist, then the whitelist.
    function integratorPrice(bytes32 feedId)
        external
        override
        returns (uint256 mid, uint256 spread, uint16 spread1, uint256 refTime)
    {
        bool exists;
        (exists, mid, spread, spread1, refTime) = _load(feedId);
        require(exists, FeedNotFound(feedId));
        require(!blacklisted[msg.sender], Blacklisted(msg.sender));
        require(integrators.contains(msg.sender), NotWhitelisted(msg.sender));
        emit PriceRead(msg.sender, feedId);
    }

    /// @dev One storage read answers both questions a read asks: does the feed exist — has its tuple
    ///      been written — and what is its data. A malformed id reads as not existing, so readers see
    ///      `FeedNotFound`.
    function _load(bytes32 feedId)
        internal
        view
        returns (bool exists, uint256 mid, uint256 spread0, uint16 spread1, uint256 refTime)
    {
        (bool ok, bytes32 key, uint256 position) = _decodeFeedId(feedId);
        if (!ok) return (false, 0, 0, 0, 0);
        uint256 word = words[key];
        if (PackedEvmLib.blockTimestampUs(word) == 0) return (false, 0, 0, 0, 0);
        (mid, spread0, refTime) = _quote(word, position);
        return (true, mid, spread0, STALL_SPREAD, refTime);
    }

    /// @dev The quote a stored word gives the feed at `position`; `refTime` is in seconds.
    ///
    ///      spread0 is the confidence plus one unit. Pyth rounds `confidence × 1e6 / price` to the
    ///      nearest integer, so the source ratio is below the stored value plus one half: plus one
    ///      keeps every decoded confidence at or above Pyth's own, as `PythOracle` does by rounding
    ///      up, and the spare half unit also covers the price's own rounding. The widest confidence
    ///      Pyth stores, 65_534, decodes to `STALL_SPREAD`; providers already halt at 65_534.
    function _quote(uint256 word, uint256 position)
        internal
        pure
        returns (uint256 mid, uint256 spread0, uint256 refTime)
    {
        (bool bounded, uint64 maxAgeUs) = PackedEvmLib.markerMaxAgeUs(PackedEvmLib.blockStalenessMarker(word, position));
        if (bounded) {
            uint256 seconds_ = PackedEvmLib.blockTimestampUs(word) / 1_000_000;
            uint256 maxAge = maxAgeUs / 1_000_000;
            refTime = seconds_ > maxAge ? seconds_ - maxAge : 0;
        }

        uint48 lane = PackedEvmLib.blockLane(word, position);
        if (!PackedEvmLib.laneHasPrice(lane)) return (0, STALL_SPREAD, refTime);
        // A mantissa below 2^27 at 8 decimals stays below 1.4e16.
        mid = PackedEvmLib.lanePrice(lane, 8);
        (bool available, uint16 confidence) = PackedEvmLib.laneConfidence(lane);
        spread0 = available ? uint256(confidence) + 1 : STALL_SPREAD;
    }

    /// @dev Whether the read of the feed at `position` returns a usable quote from `word`: the tuple
    ///      exists, mid != 0, spread0 != STALL_SPREAD, refTime != 0. No provider's own limit applies.
    ///      Equivalent to checking `_quote`, and fuzz-tested against it, but run on every feed of every
    ///      write: it reads the lane bits directly — `PackedEvmLib`'s layout — and scales the price
    ///      only when the exponent is below −8.
    function _isUsable(uint256 word, uint256 position) internal pure returns (bool) {
        unchecked {
            // refTime != 0: a bounded marker and a payload time past its bound — 0, 1 or 5 seconds, one
            // byte each in 0x050100. A timestamp of 0, an unwritten tuple, fails here too.
            uint256 marker = (word >> (6 - 2 * position)) & 3;
            if (marker == PackedEvmLib.MARKER_MORE_THAN_FIVE_SECONDS) return false;
            if (((word >> 8) & 0xFFFFFFFFFFFFFF) / 1_000_000 <= (0x050100 >> (8 * marker)) & 0xFF) return false;
            uint256 lane = word >> (208 - 48 * position);
            // spread0 != STALL_SPREAD: confidence + 1 stays below it, 0xFFFF included.
            if (lane & 0xFFFF >= STALL_SPREAD - 1) return false;
            uint256 packedPrice = (lane >> 16) & 0xFFFFFFFF;
            if (packedPrice == PackedEvmLib.PRICE_UNAVAILABLE) return false;
            // mid != 0 at 8 decimals.
            uint256 negExponent = packedPrice >> 27;
            uint256 mantissa = packedPrice & 0x7FFFFFF;
            return negExponent <= 8 ? mantissa != 0 : mantissa >= 10 ** (negExponent - 8);
        }
    }
}
