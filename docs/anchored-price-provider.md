# Anchored Price Provider (APP) — creation & lifecycle flow

The **Anchored Price Provider (APP)** is the one standard price provider for public pools. Every quote
it returns is **clamped to a reference band** derived from the anchor oracle's own uncertainty:

```
bid       = min(refBid, custom_bid)
ask       = max(refAsk, custom_ask)
reference = mid                    ← the anchor's, always
```

The quote is three values: the two executable edges and the **reference price** the consumer charges
its fee against (`bid <= reference <= ask`, enforced by the consumer). The APP's reference is the
anchor's own mid — carried as the exact `midNum/midDen` ratio and divided out once, never derived from
the shaped edges. No source, confidence, `marginStep` or spread multiplier can move it, which is
precisely why an instant `setSource` cannot inflate the fee base: a wider quote costs the widener a
worse execution price, not the LPs a bigger fee.

The **audit-once guarantee**: the final quote is *never tighter* than the reference interval.
For a single feed this is `mid · (1 ± (spreadBps · spreadMult + minMargin))`, with spread
and margin converted to fractions. For a synthetic pair, keep each leg's multiplied relative
uncertainty separate (`uBase`, `uQuote`) and divide the opposing interval edges:

```
refBid = baseMid · (1 - uBase) / (quoteMid · (1 + uQuote)) - mid · minMargin
refAsk = baseMid · (1 + uBase) / (quoteMid · (1 - uQuote)) + mid · minMargin
mid    = baseMid / quoteMid
```

The implementation additionally propagates the E8 quanta as described below. The raw spread sum
is retained only for the optional confidence-shaped quote, which is clamped to these reference
edges. It no longer defines the synthetic reference interval.

One qualification, load-bearing: `spreadBps` enters the band **multiplied** by the per-leg
`spreadMult`, which may be set *below* 1× — so the guarantee is relative to the multiplied spread,
not the raw oracle spread, and a provider owner or a delegated updater can tighten that term (to
zero, in the limit) at any time. `minMargin` is the only term nobody can move after deployment, and
it is required to be strictly positive.

A custom source, confidence or `marginStep` may widen a quote beyond the interval; any tighter
edge is clipped to the reference. This is enforced by the band clamp (`min`/`max` vs the reference
`refBid`/`refAsk`), the `bidOut >= askOut` halt, and Floor/Ceil rounding — so a source is never reviewed:
the reference bounds how wrong it can be.

In **source mode** that bound is one-directional. Inward, the source is clipped at the live reference
band, so it can never quote inside the anchor's own uncertainty. Outward, nothing bounds it: the pool
quotes as wide as the source says. A source that derives its quote from a venue an outsider can move
therefore hands that outsider the pool's price, with no privileged action and nobody behaving
maliciously. Note what widening does *not* reach: the reference price, and therefore the consumer's
fee. A source must return a reference of its own — exactly three words, with
`bid <= reference <= ask` — or the read halts; the value is validated and then discarded.

That is an accepted position rather than a gap: **bounding the outward side is the
operator's due diligence.** Point a source only at a venue whose price you would quote directly, and
treat `setSource` as a change to the pool's pricing rather than a bounded, reversible knob.

**8-decimal quantization cover.** Each stored mid represents a pre-normalization benchmark in
`[mid, mid+1)/1e8`, so the upstream interval's upper edge is `(mid+1)/1e8 · (1 + u)`. Single-feed
quoting applies the uncertainty and the margin to that honest upper bound: the ask is
`(mid+1)/1e8 · (1 + u + minMargin)`, rounded up. Quantization and uncertainty compound; taking the
wider of the plain band `mid · (1 + u + minMargin)` and a bare `(mid+1)/1e8` undercovers whenever
`mid · minMargin < 1 + u`, i.e. on a cheap feed with a sub-quantum margin (a $0.000001 token at 1%
uncertainty and 1 bps margin would quote ~0.9% under the upstream ask). The bid stays at the floored
band edge `mid · (1 − u − minMargin)`, which is conservative because the true mid is at or above it.

For a **synthetic** cross, propagate both quanta through the interval calculation itself: use
`baseMid` and `quoteMid+1` for the bid, `baseMid+1` and `quoteMid` for the ask, together with the
respective uncertainty factors. Quantization and uncertainty compound; taking the wider of two
separate covers would miss part of the interval on cheap feeds. Round the bid down and ask up to
Q64, then subtract/add `ceil(mid · minMargin)` in Q64 once per side. This can widen each edge by
less than two Q64 units compared with a single exact division including the margin.
`referencePrice` remains the floored Q64 ratio of the stored mids.

Enforced in `_computeBidAsk` (`contracts/AnchoredPriceProvider.sol`). The plain provider's cover in
`PriceProvider._getQuote` (step 6) applies the same principle to its own shaping: the ask is
`(mid + 1)/1e8` scaled by the full configured factor `(1 + spread · confidence) · stepAskFactor`,
floored at 1× so that a negative `marginStep` narrows the confidence widening but can never drag the
honest upper bound *below* `mid + 1`, where `ASK >= true price` would break exactly where the cover is
supposed to hold. Its inversion guard still runs on the pre-cover shaped pair, so the extra quantum
cannot mask a misconfigured `marginStep`.

Contracts: `contracts/AnchoredPriceProvider.sol`, `contracts/AnchoredProviderFactory.sol`,
interface `contracts/interfaces/IAnchoredProviderFactory.sol`. One factory instance is deployed **per
chain**, with the chain's reference oracles admin-allow-listed on that same instance — Pyth +
Chainlink on every chain except megaeth, whose `ChainlinkOracle` is deployed but not allow-listed
(Pyth alone there); avalanche's allow-listed `PythOracle` cannot receive pushes yet (see
`DEPLOYMENTS.md` for the deployed address and the per-chain matrix).

---

## Actors & roles

| Actor | Role | Can do |
|---|---|---|
| **Factory admin** (multisig) | `ADMIN_ROLE` on the factory | curate the oracle allow-list (`addOracle`/`removeOracle`), define envelopes (`setEnvelope`/`removeEnvelope`), assign feed classes (`setFeedClass`) |
| **Creator** | permissionless | call `createAnchoredProvider` — becomes the provider's `providerOwner` |
| **Provider owner** | per-provider | `setSource`, `grantUpdater`/`revokeUpdater`, `transferProviderOwnership`, and the tuning setters (`setConfidence`, `setSpreadMultipliers`, `setMaxStaleness`) |
| **Updater** | per-provider, granted by owner | the tuning setters only (never `setSource`) |

The factory's allow-list and envelopes are the governance surface; **creating** a provider is then
permissionless but can only happen with parameters that were inside the admin-curated envelope.

---

## Prerequisites

Before any APP can be created against a feed:

1. **Reference oracle deployed** — `PythOracle` / `ChainlinkOracle` / `CompressedOracle`. It supplies the
   shared `OracleData{ price (8-dec mid), spread0 (0.01-bps units), spread1, timestampMs }`.
2. **Feed(s) have data in that oracle.** The oracles are registrationless — there is no registration
   step and no registrar role. A **Pyth / Chainlink** feed exists once its first provider-signed update
   lands (until then oracle reads revert `FeedNotFound`); a **Compressed** feed exists once its creator
   pushes into the corresponding slot. Provider creation itself does not validate the feed — a provider
   anchored to a feed with no data deploys fine and simply halts at read time until data arrives.
3. *(For live pool reads, not for creation itself)* the oracle's read-access layer must admit the consuming
   pool: its AMM factory `addApprovedFactory(factory)` + the pool `register(feedId, pool, factory)`. See
   the `OracleBase` natspec (`contracts/oracles/providers/OracleBase.sol`) for the full mechanism.

---

## The flow

```
ADMIN (multisig)                                   CREATOR (permissionless)        OWNER / UPDATER
─────────────────                                  ────────────────────────       ───────────────
0. deploy AnchoredProviderFactory  ──┐
   (one per chain)                    │
1. addOracle(referenceOracle)         │ allow-list
2. setEnvelope(classId|DEFAULT_CLASS) │ param bounds
3. setFeedClass(feedId, classId)      │ (optional; else DEFAULT_CLASS)
                                      ▼
                              4. createAnchoredProvider(oracle, baseFeedId, …)
                                 ├─ oracle ∈ allow-list?         → else OracleNotAllowed
                                 ├─ classId = feedClass[feed] or DEFAULT_CLASS
                                 ├─ envelope exists?             → else EnvelopeNotFound
                                 ├─ params ∈ envelope?           → else ParamsOutOfEnvelope
                                 └─ new AnchoredPriceProvider(…)  → ProviderDeployed
                                                                  ▼
                                                       5. setSource / setConfidence /
                                                          grantUpdater / transferProviderOwnership
                                                                  ▼
                                                       6. pool reads getQuote()
                                                          → (bid, ask, referencePrice)
                                                          (eligibility: factory.isProvider(p))
```

### Step 0 — Deploy the factory (one per chain)

The factory is deployed once per chain by the maintainers' production deploy pipeline, through
CreateX CREATE3 (deterministic address, same across chains for the same salt) — that pipeline
and its tooling are not part of this repo; see [`DEPLOYMENTS.md`](../DEPLOYMENTS.md) for the
addresses it produced. The constructor is `constructor(address _admin)` and the **allow-list starts
empty**; the deploy step immediately calls `addOracle` for each oracle lane the chain has (Pyth
and/or Chainlink) and sets the `DEFAULT_CLASS` envelope.

Redeploying only the factory at a fresh salt while reusing existing oracles (re-wiring both oracles
and the `DEFAULT_CLASS` envelope) is likewise a maintainer-only operation.

### Step 1 — Curate the oracle allow-list (admin)

```solidity
factory.addOracle(referenceOracle);     // ADMIN_ROLE; ZeroOracle / OracleAlreadyAllowed
factory.removeOracle(referenceOracle);  // only blocks NEW providers
```

Removal does **not** affect already-deployed providers: each holds its oracle immutably and stays
`isProvider() == true`.

### Step 2 — Define a parameter envelope (admin)

An `Envelope` is the per-pair-class box of allowed clamp parameters. Providers can only be created with
parameters inside it.

```solidity
struct Envelope {
    uint256 minMarginMin;  uint256 minMarginMax;   // BPS_BASE_U scale (1 bps = 1e14)
    uint256 stalenessMin;  uint256 stalenessMax;   // seconds
    uint256 spreadMultMax;                          // ceiling for maxSpreadMult (1e18 = 1.0×)
    bool    exists;
}
factory.setEnvelope(classId, envelope);  // ADMIN_ROLE
```

`setEnvelope` rejects (`BadEnvelope`) any box that is empty or whose corners fall outside the provider's
hard bounds — so every point inside an accepted envelope is constructor-valid and `create()` can only
fail with `ParamsOutOfEnvelope`, never a confusing provider-level revert:

- `classId != 0`
- `minMarginMin > 0` (the provider constructor rejects `minMargin == 0` — `MinMarginZero`)
- `minMarginMin <= minMarginMax`
- `stalenessMax <= 7 days`, `stalenessMin <= stalenessMax`
- `spreadMultMax >= 1e18` (must admit the 1.0× default)

The envelope has no construction-time band-width constraint. Reads fail closed on **each leg's
raw spread >= 65534**, before applying its multiplier. This rejects the Pyth/Chainlink saturation
ceiling and the 65535 stall sentinel; an honest value rounded to exactly 65534 is also rejected
because it cannot be distinguished from a clipped value. A zero multiplier cannot bypass this guard.

Reads also reject nonpositive interval bounds and a pre-quantization upper relative deviation
plus minMargin reaching 100%. For a synthetic pair that deviation is
`(uBase + uQuote)/(1 - uQuote)`, rounded up, rather than the linear sum. Q64 underflow/overflow
and invalid source output still halt. The oracle storage format is unchanged: direct
`integratorPrice` consumers must implement their own saturation guard.

**`DEFAULT_CLASS`** = `keccak256("AnchoredProviderFactory.DEFAULT_CLASS")` is the fallback class for feeds
with no explicit class. Configure it once via `setEnvelope(factory.DEFAULT_CLASS(), …)`; until then,
unclassified feeds revert `EnvelopeNotFound(DEFAULT_CLASS)` at create.

> Production `DEFAULT_CLASS` envelope (live and identical on all ten chains):
> `minMarginMin 1e11 (0.001 bps), minMarginMax 1e15 (10 bps), stalenessMin 0, stalenessMax 60 s,
> spreadMultMax 2e18 (2.0×)`.
>
> ⚠️ Margins are on the `BPS_BASE_U = 1e18` scale (1 bps = `1e14`), while the oracles' `spread0` is
> in 0.01-bps units (one spread unit = `1e12` on the margin scale) — don't mix the two. The `1e11`
> floor is deliberately loose: it is the lower *bound* a curator may create above, not a
> recommended margin — with a near-zero `minMargin` the band rests almost entirely on the oracle's
> own spread.

### Step 3 — Assign feeds to classes (admin, optional)

```solidity
factory.setFeedClass(feedId, classId);  // classId 0 unassigns → falls back to DEFAULT_CLASS
```

A non-zero `classId` must already have an envelope (`EnvelopeNotFound` otherwise). Feeds left unassigned
use `DEFAULT_CLASS` at create time.

### Step 4 — Create the provider (permissionless)

```solidity
address provider = factory.createAnchoredProvider(
    oracle,             // must be in the allow-list
    baseFeedId,         // its class drives the envelope
    quoteFeedId,        // 0 = single-feed; else synthetic ratio
    minMargin,          // per-side margin, 1e18 scale (1 bps = 1e14); MUST be > 0
    maxRefStaleness,    // seconds; 0 = reference must be same-block
    maxSpreadMult,      // per-leg spread-multiplier ceiling (1e18 = 1.0×)
    mutableParams,      // false = immutable, true = customizable
    marginStep,         // fixed shaping bias (NOT envelope-bound)
    baseToken,          // pair tokens — mandatory (the oracles are token-free)
    quoteToken,
    init                // InitialConfig: (source, baseMaxStaleness, quoteMaxStaleness,
);                      //                 baseSpreadMult, quoteSpreadMult)
```

Checks, in order: `oracle ∈ allow-list` (`OracleNotAllowed`) → resolve `classId` → `envelope.exists`
(`EnvelopeNotFound`) → `minMargin / maxRefStaleness / maxSpreadMult` each within the
envelope (`ParamsOutOfEnvelope`) → deploy `new AnchoredPriceProvider(...)`. The provider is recorded
(`_providers`, `providerOwner = msg.sender`) and `ProviderDeployed` is emitted.

#### Parameters

| Param | Meaning |
|---|---|
| `oracle` | which allow-listed reference oracle to anchor to |
| `baseFeedId` | the feed; **single-feed** mid = `price(baseFeedId)`. Its class selects the envelope |
| `quoteFeedId` | optional 2nd feed for **synthetic** ratio: mid = `price(base) / price(quote)` (e.g. BTC/USD ÷ ETH/USD = BTC/ETH); `0` = single-feed |
| `minMargin` | per-side margin on top of the oracle spread, `1e18` scale (1 bps = `1e14`). **Must be > 0** (`MinMarginZero`): it is the only band term no live knob can shrink — with a zero floor the band rests entirely on the oracle's own spread, and a spread of one unit yields a ~0.0001%-wide band that passes every guard |
| `maxRefStaleness` | seconds; the cap on the per-leg `baseMaxStaleness` / `quoteMaxStaleness`, which are what reads enforce — a reference older than its leg's bound **halts** quoting (`FeedStalled`). `0` = must be in the current block |
| `maxSpreadMult` | per-leg spread-multiplier ceiling (`1e18` = 1.0×); must be `>= 1e18` and `<=` the envelope's `spreadMultMax`. Bounds how far a live multiplier can widen the band |
| `mutableParams` | `false` → fully immutable (only `setSource`); `true` → customizable (`confidenceParam` + the per-leg staleness/multiplier knobs tunable via factory) |
| `marginStep` | fixed shaping bias, immutable, applied to the step factors at construction. **NOT** envelope-bound — the band clamp neutralizes any sign. Requires `\|marginStep\| < 1e18` |
| `baseToken` / `quoteToken` | the pair tokens — **mandatory**, non-zero, distinct (the oracles are token-free; tokens live only on the provider) |
| `init` | `InitialConfig` applied at construction through the same validation the setters use: `(source, baseMaxStaleness, quoteMaxStaleness, baseSpreadMult, quoteSpreadMult)`; pass `(0, maxRefStaleness, maxRefStaleness, 1e18, 1e18)` for the plain reference-mode default |

Provider-constructor guards (all satisfied automatically when params are in a valid envelope, except the
non-envelope-bound `marginStep` and `init`): `maxRefStaleness <= 7 days`
(`MaxRefStalenessOutOfBounds`), `minMargin > 0` (`MinMarginZero`),
`maxSpreadMult >= 1e18` (`MaxSpreadMultOutOfBounds`), `|marginStep| < 1e18`
(`MarginStepOutOfBounds`), tokens non-zero and distinct; the `init` legs go through the same
validation the setters use (`SpreadMultOutOfBounds` above `maxSpreadMult`, `StalenessOutOfBounds`
above `maxRefStaleness`). Feed existence is **not** checked at
construction — a feed with no data halts at read time instead.

### Step 5 — Curate the provider (owner / updater)

```solidity
factory.setSource(provider, newSource);                 // owner; 0 = reference mode. Instant — band bounds any source
factory.setConfidence(providers, values);               // owner/updater; mutableParams only. ≤ 1_000_000, 1-min cooldown
factory.setSpreadMultipliers(providers, baseM, quoteM); // owner/updater; mutableParams only; each ≤ maxSpreadMult, 1-min cooldown
factory.setMaxStaleness(providers, baseS, quoteS);      // owner/updater; mutableParams only; each ≤ MAX_REF_STALENESS, 1-min cooldown
factory.grantUpdater(provider, updater);                // owner; delegates the tuning setters (not setSource)
factory.revokeUpdater(provider, updater);               // owner
factory.transferProviderOwnership(provider, newOwner);  // owner
```

With `confidence = 0` and `marginStep = 0` a customizable provider's shaped quote degenerates to the band
edges — behaviorally identical to the immutable variant.

### Step 6 — Consume from a pool

Public-pool eligibility is the machine-checkable predicate **`factory.isProvider(provider) == true`**
(deployed by this factory ⇒ clamp-bounded with parameters that were inside the envelope at deploy time).

The read path is **attributed and non-view** (the Pyth/Chainlink oracles disable view reads): the pool
marks itself in-swap with this provider and calls `getQuote()` (no args); the provider forwards
the pool (its `msg.sender`) to `oracle.price(feedId, pool)`, which binds the read via
`pool.inSwap() == provider`. This requires the oracle to have the pool's factory approved and the pool
registered (Prerequisite 3).

---

## Errors quick-reference

| Error | Where | Cause |
|---|---|---|
| `ZeroOracle` / `OracleAlreadyAllowed` / `OracleNotFound` | `addOracle`/`removeOracle` | bad allow-list op |
| `BadEnvelope` | `setEnvelope` | empty class, inverted range, or corner outside provider hard bounds |
| `EnvelopeNotFound(classId)` | `setFeedClass`, `createAnchoredProvider` | class/`DEFAULT_CLASS` envelope not configured |
| `OracleNotAllowed(oracle)` | `createAnchoredProvider` | oracle not in the allow-list |
| `ParamsOutOfEnvelope` | `createAnchoredProvider` | a clamp param fell outside the feed's envelope |
| `MinMarginZero` / `MaxRefStalenessOutOfBounds` / `MaxSpreadMultOutOfBounds` / `MarginStepOutOfBounds` | provider constructor | param outside the provider's hard bounds (unreachable through a valid envelope, except `marginStep`) |
| `SpreadMultOutOfBounds` / `StalenessOutOfBounds` | constructor (`init` legs) and the tuning setters | per-leg multiplier above `maxSpreadMult`, per-leg staleness above `maxRefStaleness` |
| `ConfidenceParamOutOfBounds` | `setConfidence` | confidence above `CONFIDENCE_MAX` (1e6 = 100×) |
| `FeedNotFound` | oracle read path (`getQuote`) | the feed has no data yet in the reference oracle (its first verified update hasn't landed) |
| `FeedStalled` | oracle read path (`getQuote`) | stale reference, saturated/stalled spread, guard violation, nonpositive/oversized interval — or a source that reverted, returned anything other than three words, quoted zero/inverted, or placed its reference outside its own `[bid, ask]` |
| `NotProviderOwner` / `NotProviderUpdater` / `ImmutableProvider` / `CooldownNotElapsed` | curator controls | wrong caller / immutable variant / tuning-setter cooldown |
| `ProviderNotTracked` / `LengthMismatch` | factory curator controls | provider not created by this factory / batch array lengths differ |
| `OnlyFactory` | provider setters | provider setter called directly instead of through the factory |

## Scripts

| Script | Purpose |
|---|---|
| `script/CreateAnchoredProvider.s.sol` | create one provider through a deployed factory (see the [creation quickstart](./anchored-price-provider-quickstart.md)) |

The production deploy, factory-redeploy, and oracle-allow-list-configuration scripts are
maintainer-only tooling and are not part of this repo.
