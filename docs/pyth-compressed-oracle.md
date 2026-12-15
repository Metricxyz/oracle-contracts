# Pyth Compressed Oracle — Pyth Lazer's packed EVM payload

`PythCompressedOracle` stores Pyth Lazer prices delivered in the `PackedEvm` payload: up to 255 feeds
that Pyth signs together, in groups of four, each group kept in a single storage word. It serves the
same attributed read surface as `PythOracle` — `price(feedId, pool)`, `integratorPrice`,
`priceGuard`, pool registration — because it inherits the same base, `OracleBase`. It overrides the
base's `price` and `integratorPrice` only to read a feed from its tuple's word; the gate in them is
the base's, check for check. `PriceProvider`, `AnchoredPriceProvider`, their factories and the pools
work with it unchanged.

Use it instead of `PythOracle` when push cost matters: one verified envelope writes every newer group
it carries, one storage write per group of four feeds, and a relayer that loses a race pays almost
nothing. Use `PythOracle` where the full precision of a Lazer price matters: a packed price keeps
about eight significant digits.

The format is Pyth's: `pyth-network/pyth-lazer-public`, `sdk/rust/protocol/src/payload/packed_evm`.
Its golden vectors are the cross-language contract; this repository's tests decode them.

## The decoder: `PackedEvmLib`

`contracts/oracles/utils/PackedEvmLib.sol` decodes the format and nothing else: no
storage, no verification, no policy on feed order. Its checks are those of Pyth's reference
deserializer, and it reverts with one error per broken rule: `InvalidMagic`, `NoFeeds`,
`InvalidLength`, `NonZeroPadding`, `TimestampMismatch`, and `BlockOutOfRange` for an index past the
last block. It allocates nothing and reads either a payload in memory — the bytes
`PythLazer.verifyUpdate` returns — or one in calldata:

| Function | Returns |
|---|---|
| `validate` / `validateCalldata` | channel, feed count, payload timestamp, after checking the whole payload |
| `parseHeader` / `parseHeaderCalldata` | the same, checking the header and length only |
| `getBlock` / `getBlockCalldata` | a block's four feed ids, its word and how many slots hold feeds |
| `checkBlock` | reverts unless a block's padding is zero and its timestamp is the payload's |
| `blockFeedId`, `blockLane`, `blockTimestampUs`, `blockStalenessMarker` | one field of a block |
| `laneHasPrice`, `laneNegExponent`, `laneMantissa`, `lanePrice`, `laneConfidence` | one field of a lane; `lanePrice` scales to up to 68 decimals, floored |
| `markerMaxAgeUs` | the oldest a feed can be under a marker; unbounded for marker 3 |

It is MIT-licensed and compiles from Solidity 0.8.13 on. `PythCompressedOracle` builds its push
and read paths on it.

## The format

A `PackedEvm` payload, big-endian:

| Offset | Size | Field |
|---|---|---|
| 0 | 4 | magic `PEVM` (`0x5045564d`) |
| 4 | 1 | channel id |
| 5 | 1 | feed count N, 1..255 |
| 6 | 48 per block | ⌈N / 4⌉ blocks, four feeds each |

Each block:

| Offset | Size | Field |
|---|---|---|
| 0 | 16 | four `uint32` Pyth Lazer feed ids, zero past N |
| 16 | 32 | the word |

Pyth fills the blocks with the subscription's feeds in the order they were subscribed, four at a
time; the last block is zero-filled past N. The word is the value the oracle stores:

| Bits | Field |
|---|---|
| 255..64 | four 48-bit lanes, one per feed id, in the same order; zero past N |
| 63..8 | `uint56` Unix timestamp in **microseconds** — the payload time, the same in every block |
| 7..0 | four 2-bit staleness markers, the first lane's in bits 7..6; zero past N |

Each lane:

| Bits | Field |
|---|---|
| 5 | the price's decimal exponent, negated |
| 27 | the price mantissa: price = `mantissa × 10^(−exponent)` |
| 16 | confidence: `confidence / price` in 0.01-bps units (fraction × 1e6) |

All 32 price bits set mean the feed has no price: none was published, it was not positive, or it
cannot be packed. Pyth rounds the confidence ratio to the nearest integer; `0xFFFF` means the
confidence is unavailable — none was published, it is negative, or the ratio, rounded, reaches 65,535: about 6.55%. The
widest value Pyth stores is therefore 65,534.

A staleness marker bounds how long before the payload time the feed last updated:

| Marker | Last update |
|---|---|
| 0 | at the payload time |
| 1 | up to 1 second before it |
| 2 | up to 5 seconds before it |
| 3 | more than 5 seconds before it, or unknown |

A feed with marker 3 keeps its price in the lane: the age is reported, not acted on, by Pyth.

⚠️ Not `CompressedOracleV1`'s encoding, despite the same 32-bit price width: the price exponent is
decimal, not a binary shift; the timestamp is in microseconds, not milliseconds; and the confidence
is a plain integer, not a codebook index. Neither contract can read the other's words.

## Identity: tuples and feed ids

A tuple is one block's feed ids, 1..4 of them, strictly ascending. The same ids are the same tuple
for every relayer and every reader, so one signed update serves all of them. There is no creator,
namespace, slot number or registration: any relayer may submit any signed update.

Because Pyth groups feeds in subscription order, a relayer subscribes in sorted groups of four: for
the tuples `(1, 2, 6, 7)` and `(397, 3185)`, the subscription is `[1, 2, 6, 7, 397, 3185]`. A payload
with any group out of order reverts `InvalidPayload`. Inserting a feed into a subscription shifts
every later group. Appending keeps every existing tuple only while the last group is full: a feed
appended to a partial last group joins that group and changes its tuple.

A feed's id is the tuple plus the feed's position in it:

| Byte | Field |
|---|---|
| 0 | `FEED_ID_VERSION` (`0x01`) |
| 1..16 | the four ids, zero past the count |
| 17 | the count |
| 18..30 | zero |
| 31 | the position, below the count |

Compute it with `feedIdOf(ids, position)`, passing one group's ids — ascending, no repeats. Exactly
one id reads each feed: the version and reserved bytes are checked on every read, and a
non-canonical tuple is never written.

A tuple's composition is part of every one of its feeds' ids. Moving a feed into a different tuple
gives it a new id, and providers pin the id at construction. Choose tuples once.

## Pushing

Calldata is one or more signed EVM envelopes, concatenated exactly as Pyth delivers them: 71 bytes of
envelope header, whose last two bytes are the payload length, then the payload. No prefix and no
selector: the first four bytes are the envelope magic `0x2a22999a`, which no function of this
contract uses. Calldata that does not split into whole envelopes reverts `BadCalldataLength`.

For each envelope, in order:

1. `PackedEvmLib` checks the payload against the format above and reverts with its own errors. Then
   every group must be strictly ascending, or the call reverts `InvalidPayload`.
2. If no tuple in it is newer than its stored word, the envelope is skipped **before** the signature
   is checked. Racing relayers that lose pay for storage reads, not for verification.
3. The envelope is verified once, through Pyth's `PythLazer.verifyUpdate`. A bad signature reverts the
   whole call. The bytes PythLazer reports as verified must equal the bytes parsed in step 1.
4. A payload time more than `MAX_TIME_DRIFT` ahead of the block stores nothing and emits
   `FeedSkippedFutureTimestamp` for each feed of each newer tuple.
5. Otherwise each newer tuple's word is stored, and `FeedUpdated` is emitted for each of its feeds
   whose quote is usable after the write or was usable before it (see below). A tuple that is not
   newer is left as it is; a tuple repeated in one payload is written once, from its first block.

`FeedUpdated` is what a block builder orders a maker update by: the push carrying
`FeedUpdated(feedId)` goes ahead of the swaps that read `feedId` in the same block. A quote is usable
when the read returns `mid != 0`, `spread0 != STALL_SPREAD` and `refTime != 0` — the oracle's own
stall signals, before any provider's limits. The rule therefore notarizes a feed going into a halt
as well as out of one, so a protective halt can be ordered ahead of the swaps it should stop. A
write between two halted states emits nothing: every reader halts in either order, and a feed that
stays halted costs no event gas. The event marks an ordering dependency; it does not attest that
the new quote is usable or fresh.

To check a tuple's freshness before pushing, read the stored word with `eth_getStorageAt` at
`keccak256(abi.encode(tupleKey, uint256(12)))`, where
`tupleKey = keccak256(abi.encode(uint256(ids), uint256(count)))` and `ids` packs the four `uint32`
ids into 128 bits, the first id highest. The payload time is bits 63..8 of that word. There is no
public getter: like `PythOracle`, the contract exposes prices only through the gated read paths.

The contract pays Pyth's verification fee (1 wei) from its own balance for every verified envelope.
Keep it funded: send ETH with a push or to the contract directly. PythLazer has no fee setter, so its
fee can only change through an upgrade of Pyth's contract; if it ever exceeds 1 wei, pushes revert
until this oracle is redeployed.

## Reading

`price(feedId, pool)` and `integratorPrice(feedId)` are gated exactly like `PythOracle`'s: the pool
must be registered for the feed and report `inSwap() == msg.sender`, integrators must be
whitelisted, blacklisted callers are refused, and `getOracleData` reverts `ReadDisabled`. An id that
was never written reverts `FeedNotFound`.

| Return | Value |
|---|---|
| `mid` | the price at 8 decimals, floored |
| `spread` | `spread0`: the confidence plus one unit — the uncertainty both price providers size their band with |
| `spread1` | always `STALL_SPREAD`: the format carries no second spread |
| `refTime` | the payload time in seconds, floored, minus the marker's bound: 0, 1 or 5 seconds, never below 0; 0 for marker 3 |

Why one unit is added: Pyth rounds the confidence ratio to the nearest integer, so the source ratio
is below the stored value plus one half. Plus one keeps every decoded confidence at or above the
source's, and above it by at most 1.5 units, 0.015 bp. The spare half unit also covers the price's
own rounding.

Why `refTime` is shifted: the marker bounds the feed's age from above, so subtracting the bound means
a feed can only look older than it is, never fresher, and every staleness check downstream stays
fail-closed. A feed updated at the payload time keeps the whole staleness budget; under marker 1 it
reads one second older, under marker 2 five seconds older. Marker 3 has no bound, so `refTime` is 0
and every staleness check fails.

Payload time can run ahead of the block by up to `MAX_TIME_DRIFT`, and such a payload reads as
younger. Both providers treat a `refTime` later than the block as stale, whatever their staleness
bound: a payload whose `refTime` is ahead of the block is stored but unreadable until the block
catches up, and older payloads cannot replace it meanwhile. Keep `MAX_TIME_DRIFT` to a few seconds.

The future-time check compares whole seconds, like the other oracles in this repository.

## When a read stalls

Every rule fails closed. Providers halt on `mid == 0`, on `spread0 == STALL_SPREAD` and on a stale
`refTime`; `AnchoredPriceProvider` also halts on `spread0 == 65,534`.

| Lane | Read |
|---|---|
| no price | `mid` 0, `spread0` = `STALL_SPREAD` |
| confidence `0xFFFF` — missing, or above about 6.55% | `spread0` = `STALL_SPREAD`; the price is still decoded |
| confidence 65,534 | `spread0` = `STALL_SPREAD` |
| marker 3 — no update within 5 seconds, or no update time | `refTime` 0; the price is still decoded |
| payload time older than the provider's staleness bound | the provider halts on `refTime` |

A newer word replaces the stored one whole, so a feed that loses its price or its age bound halts its
providers at once; it does not keep serving its last good value.

Unavailable confidence halts rather than falling back to anything else. The confidence is then
unknown or not representable, no finite substitute is known to be safe, and a wrong one would quote
a band narrower than the risk.

## Gas

Measured by `testGasComparisonFourLiveFeeds` and `testGasComparisonSixteenFeeds` in
`test/oracles/PythCompressedOracleIntegration.t.sol`, run with
`forge test --isolate`: every call is its own transaction, and the figures are whole-transaction gas
from `vm.lastCallGas`, including the 21,000 base cost and calldata. Against `PythOracle` carrying the
same feeds.

| | `PythOracle` | `PythCompressedOracle` |
|---|---|---|
| push 4 feeds, first write | 157,811 | 79,817 |
| push 4 feeds, newer data over existing data | 89,423 | 62,729 |
| push 4 feeds, already superseded (a lost race) | 71,004 | 28,149 |
| push 16 feeds, first write | 484,825 | 172,321 |
| push 16 feeds, newer data over existing data | 211,213 | 103,933 |
| read, one feed | 36,967 | 37,691 |
| read, two feeds of one tuple in one transaction | 50,192 | 49,652 |

Each further block of four feeds adds about 13,700 to a push that updates existing tuples, and about
30,800 to a first write, which creates a storage slot. A single read costs
about 700 more, for decoding the lane. When a swap reads two feeds of one tuple, the second read of
the same storage word is warm, which wins it back.

## Deployment

Constructor: `(owner, pythLazer, maxTimeDrift)`. `owner` gets `ADMIN_ROLE`; `pythLazer` is Pyth's
`PythLazer` proxy on that chain. Deploy only where Pyth Lazer exists.

Going live mirrors `PythOracle`:

1. Fund the contract for verification fees.
2. `addApprovedFactory` for the pool factories whose pools may register.
3. Optionally set price guards per feed id. An unset guard means no bound.
4. Providers created through `AnchoredProviderFactory` also need this oracle on the factory's
   allow-list; a provider deployed directly does not.
5. Each pool registers each feed id it reads, through `register`.

## What this oracle does not protect against

- **Confidence ceiling.** The widest confidence the format carries is 65,534 hundredths of a bp,
  about 6.55%. A wider confidence reads as a stall, never as a wide band. `PriceProvider` halts above
  5% and `AnchoredPriceProvider` at 65,534 anyway.
- **A confidence of zero.** The oracle reports what Pyth publishes. Where Pyth publishes a confidence
  of zero or close to it, `spread0` is one unit, and a provider's band is little more than its own
  margin.
- **Price precision.** A packed price keeps 27 bits of mantissa, about eight significant digits, not
  eight decimals. Pyth rounds it to nearest. A provider applying the confidence at 1× still covers the
  source price, because even a confidence of 0 reads as one unit, more than the price's rounding.
  Without the confidence term — a `PriceProvider` with `confidenceParam` 0, or an
  `AnchoredPriceProvider` leg whose spread multiplier is 0 — that cover is gone. What remains is the
  provider's own margin: `marginStep` and a one-quantum cover for `PriceProvider`, `minMargin` in the
  `AnchoredPriceProvider` reference band, which its shaped quote may widen. It covers the price's
  rounding only where it is wider than that rounding.
- **Representable prices.** Pyth reports no price when it is zero or negative, when its source
  exponent is positive (even where the value would fit), or when it cannot be packed: a decimal
  exponent above 0 would be needed (134,217,728 or more at exponent 0 already fails), or pushing the
  exponent up to −31 leaves no mantissa. Prices pushed to an exponent of −31 lose precision before that
  point. A **packed** price below 1e-8 floors to 0 here and halts; a source price just below 1e-8 can
  round up to 1e-8 when Pyth packs it and then reads as 1e-8.
- **Pyth's verifier.** `PythLazer` is an upgradeable contract owned by Pyth. The trusted-signer set
  and the fee are Pyth's to change.
