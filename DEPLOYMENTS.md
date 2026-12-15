# Production deployments

Current production contracts are all at version `1.1.0` (solc 0.8.33). They are deployed via CreateX
`deployCreate3` with a **permissioned** salt: the salt carries the deployer address in its first 20
bytes, and CreateX guards it as
`keccak256(abi.encodePacked(bytes32(uint256(uint160(sender))), salt))`. A CREATE3 address is
therefore a function of the deployer key and the salt version — not of bytecode or constructor
arguments — so **every contract listed below sits at the same address on every chain it is deployed
to**, and no other sender can consume one of these salts. The deploy pipeline is operated by the
maintainers; the canonical per-contract salt versions live in `script/config/salts.json`.
`node script/verify-deployment.mjs --expect 1.1.0` reconciles this file against the chains at any time.

Columns, left to right: ethereum (1), base (8453), arbitrum (42161), bsc (56), polygon (137),
avalanche (43114), monad (143), megaeth (4326), hyperevm (999), robinhood (4663), xlayer (196), elysium (99901).

| Contract | Address | salt | eth | base | arb | bsc | polygon | avax | monad | megaeth | hyper | robin | xlayer | ely |
|---|---|---|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|
| `CompressedOracleV1` (`kind = "compressed"`) | `0xE844701934D9C6085B292e428F41b911cC0b3872` | v1 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| `PriceProviderFactory` | `0x050502eE4Da0eE2a9D44eE6046310F9f1532aCF2` | v1 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| `PythOracle` (`kind = "pyth-lazer"`) | `0x30a88bf894D1b806125a23ebf23D715496fD7102` | v1 | ✓ | ✓ | ✓ | ✓ | ✓ | ◐ | ✓ | ✓ | ✓ | ✓ | — | — |
| `ChainlinkOracle` (`kind = "chainlink-datastreams"`) | `0x810A649974f21bB6D3b2E781597EdBDAabe82228` | v1 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ◐ | ✓ | ✓ | ✓ | — |
| `AnchoredProviderFactory` | `0xb0eAE19259500Ac4Ca59b9a5cb8cDB2Da8076F0A` | v1 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | — |
| `MultiplierOracle` (`kind = "multiplier"`) | `0x6c38232B0597ef335bCdC86029cDc9e23A17F166` | v2 | — | ✓ | — | ◐ | — | — | — | — | — | ✓ | — | — |
| `B20AssetParams` | `0x1D4995C8d5e8946cd2A60Baa25802Bb7D877E41c` | v2 | — | ✓ | — | — | — | — | — | — | — | — | — | — |
| `RobinhoodStockTokenParams` | `0xCefea5dE67DF272c994d8a67cB4dd4bB495EE420` | v2 | — | — | — | — | — | — | — | — | — | ✓ | — | — |
| `BStockParams` | `0x5A95F8Bd6C238CFE84aF2e81395D997129022cf9` | v2 | — | — | — | ◐ | — | — | — | — | — | — | — | — |

The `◐` cells are deployed at the canonical address but waiting on an upstream dependency (see
[Per-chain notes](#per-chain-notes)) or, for the multiplier oracle on bsc, on the Safe batch that wires
it. `—` means not deployed on that chain: the multiplier oracle and its adapters exist only where
tokenized stocks with an on-chain multiplier do (see
[the multiplier oracle](#the-multiplier-oracle-base-robinhood-and-bsc)), and elysium carries only the
compressed lane (see [Per-chain notes](#per-chain-notes)).
Five contracts share one salt version, `production-v1`, and the four multiplier contracts share
`production-v2`. `version()` is `1.1.0` for every oracle and factory. `ChainlinkOracle` decodes Data
Streams v3, v4 and High Frequency Streams reports. The multiplier params adapters version their
answers: `1.2.0` on base and robinhood, `1.3.0` on bsc.

The `AnchoredProviderFactory` allow-list holds the `PythOracle` and the `ChainlinkOracle` wherever
each is live, plus the `MultiplierOracle` on base and robinhood. megaeth lists only the `PythOracle`,
and xlayer only the `ChainlinkOracle` (see [Per-chain notes](#per-chain-notes)). The factory's
`getOracles` is the authority on what is listed.

**Same address does not mean same bytecode.** Constructor arguments baked into the runtime as
immutables differ per chain. **polygon runs a 10-second future tolerance** (`maxTimeDrift = 10`;
every other chain carries 0), so on polygon all three oracles' runtimes differ from their siblings,
and `ChainlinkOracle` additionally bakes a per-chain `feeToken` — giving it four distinct runtimes
(ethereum, base, arbitrum and polygon each their own; the seven chains with no fee token share one).
The nine non-polygon `PythOracle`s are byte-identical (runtime keccak `0xd7169b76…7ca2`, 9,829
bytes), as are the ten non-polygon `CompressedOracleV1`s (`0x546b1ee2…f340`, 8,662 bytes) other than
elysium's, whose runtime differs from them only in the trailing CBOR metadata hash (`0xeaf96911…0967`,
same executable code); the two factories take no per-chain constructor arguments and are
byte-identical on every chain that carries them. The
pinned per-chain ledger of full runtime hashes is `script/config/codehashes.json` (checked by
`verify-deployment.mjs`), while `_deploy`'s reference check compares metadata-stripped code against
a local build.

**ethereum's Pyth lane is live.** Pyth Lazer has code on mainnet at its chain-constant address
`0xACeA761c27A909d4D3895128EBe6370FDE2dF481` (a proxy, and it has accepted real pushes). The
canonical `PythOracle` is deployed, funded and allow-listed: the mainnet `AnchoredProviderFactory`
allow-list holds the Pyth oracle next to the Chainlink oracle. The mainnet
anchored providers created so far all anchor to *Pyth*, so mainnet quoting depends on the Pyth
pusher's liveness rather than on the Chainlink lane. Those providers bound reference staleness at
15 seconds, so a push gap wider than that halts them fail-closed until the next push — monitor feed
`refTime` freshness against that bound, along with the fee balance below.

**bsc's Chainlink lane** verifies through the BNB Data Streams `VerifierProxy 2.0.0` at
`0xF276a4BC8Da323EA3E8c3c195a4E2E7615a898d1` (no FeeManager).

**Units and the DEFAULT_CLASS envelope.** `spread0` is emitted in 0.01-bps units (fraction × 1e6),
so `confidenceParam = 10_000` is a true 1× multiplier. The `AnchoredProviderFactory` DEFAULT_CLASS
envelope is identical on every chain that carries the factory: `minMarginMin = 1e11` (0.001 bps), `minMarginMax = 1e15`
(10 bps), staleness 0–60 s, `spreadMultMax = 2e18` (2.0×). The envelope has **no spread cap**: a
wide oracle spread widens a provider's band rather than halting it, and the only spread-related
halts are a leg's raw spread >= 65534 (the Pyth/Chainlink saturation ceiling and the 65535 stall
sentinel) and a band reaching 100% half-width, both fail-closed at read time.

**The `PythOracle` needs a native-token balance.** It pays a 1-wei Pyth Lazer verification fee per
push out of its own balance; at zero balance every relay reverts with `Insufficient fee provided`.
Every `PythOracle` is funded to 1e9 wei (1 gwei) — the deploy script's `PYTH_FUND_WEI` default, and
effectively inexhaustible at a billion pushes. The balance is public (`cast balance`) and belongs on
the monitoring list — watch the *direction*, not just non-zero: a balance that stops decreasing means
the pusher died, and 1-wei pool-registration fees can even push it up. See §5 of
[`docs/mm-operations-guide.md`](./docs/mm-operations-guide.md).

## The multiplier oracle (base, robinhood and bsc)

`MultiplierOracle` prices tokenized stocks whose redemption ratio is an on-chain multiplier, as
`share price × multiplier` over the chain's `PythOracle` ([`docs/multiplier-oracle.md`](./docs/multiplier-oracle.md);
integrator steps in [`docs/multiplier-oracle-quickstart.md`](./docs/multiplier-oracle-quickstart.md)).
It runs on the chains whose stock tokens it reads, each with the adapter of that chain's token family
on its allow-list (salt `production-v2`):

- **base** (2026-10-14): `B20AssetParams` 1.2.0, which reads Coinbase's OracleRegistry
  `0x3f3E8cf41cdd3b1D118c16471aB0113DfDDd5CaD`.
- **robinhood** (2026-10-14): `RobinhoodStockTokenParams` 1.2.0, which reads `uiMultiplier()` /
  `oraclePaused()` from the token.
- **bsc** (2026-10-25): `BStockParams` 1.3.0, which reads `uiMultiplier()` and the pause manager
  (`pauseManager()`) from Binance bStocks.

These adapters also read the token's ERC-8056 schedule: a pending change of up to 10% is priced at once
(1.3.0: only an increase), and a larger pending change, or on 1.3.0 any pending decrease, stalls the feed
until it takes effect.

On base and robinhood the oracle is a whitelisted integrator on the `PythOracle`, because the pool
gate cannot be proxied, and it is on the `AnchoredProviderFactory` allow-list; the Safe
`0xa082C768B1C40f5e980b75959D85cF245AFF0FAE` is its only admin. On bsc the deployer has granted the
Safe ADMIN, and one Safe batch (nonce 8) adds the integrator, lists the oracle on the factory and
revokes the deployer. The runtime takes the `PythOracle` as its only immutable, so it is
byte-identical on all three chains (keccak `0x1310528e…d059`).

The production-v1 deployment of 2026-09-25 (oracle `0x448d67117763B8ED3aa2af2b864fAeE83E88efB5`,
`B20AssetParams` `0x742D96a54aA7eFeabD83764E2C268D819aA5D6ac`, `RobinhoodStockTokenParams`
`0x9CF02a44280827cf145f65c4A03B0a0DF0c24D01`) is retired: on 2026-10-20 the Safe removed it from
the factory allow-list and from the `PythOracle` integrators, so every read through it reverts.

The deployment created **no feeds**. `createFeed` is permissionless, and whoever builds a provider
creates the feeds it reads. On base, feeds over the published shares below and a USDC/USD passthrough
already exist, and pools quote through them.

A stock feed reads the share's Lazer feed on the `PythOracle`. The relayer publishes US equities there
as **`Equity.Index.*/USD`**, not `Equity.US.*/USD`: AAPL is 3191, not 922. The `Equity.US` ids have no
data on any of these chains. A feed over an id that is not published reverts `FeedNotFound` on every
read. Published as of 2026-09-28 (base, robinhood) and 2026-10-25 (bsc):

| Lazer id | Feed | base | robin | bsc |
|---|---|:-:|:-:|:-:|
| 7 | `Crypto.USDC/USD` | ✓ | — | — |
| 8 | `Crypto.USDT/USD` | | | ✓ |
| 3185 | `Equity.Index.TSLA/USD` | — | ✓ | ✓ |
| 3187 | `Equity.Index.MSTR/USD` | ✓ | ✓ | ✓ |
| 3188 | `Equity.Index.NVDA/USD` | ✓ | ✓ | ✓ |
| 3191 | `Equity.Index.AAPL/USD` | ✓ | ✓ | ✓ |
| 3192 | `Equity.Index.AMZN/USD` | ✓ | — | — |
| 3194 | `Equity.Index.GOOGL/USD` | ✓ | ✓ | ✓ |
| 3196 | `Equity.Index.MSFT/USD` | — | — | — |
| 3262 | `Equity.Index.META/USD` | ✓ | ✓ | ✓ |
| 3264 | `Equity.Index.SNDK/USD` | ✓ | — | ✓ |
| 3316 | `Equity.Index.SPCX/USD` | ✓ | ✓ | ✓ |

robinhood has no USDC/USD, so a synthetic token/USDC provider there has no quote leg; a single-leg
token/USD provider works. bsc has USDT/USD (8), the quote currency of bStock pairs, and no USDC/USD.

The `Equity.Index` feeds update **around the clock, weekends included**. They were fresh within seconds
at every hour checked on both chains between 2026-09-26 and 2026-09-30, with a spread of 0.01–0.03 bp.
Pyth's symbol registry lists a 09:30–16:00 New York schedule for them, but that is not what is
published. Providers on these feeds therefore quote at all hours with a band close to their
`minMargin`, and staleness halts them only on a relayer outage. Around a corporate action the guards
are the adapters' schedule rule, the issuer's pause flag (on bsc, the bStock pause manager's transfer
halt) and the oracle's `setFeedDisabled`.

## Per-chain notes

The two `◐` lanes are **pre-claimed**: deployed at the canonical address so the lane stays on the
release's shared salt version, but not yet operational — each waits on an upstream dependency and
fails closed until it arrives. Deploying such a lane later under a fresh version would put that
chain's oracle at a different address than its siblings, which is what the pre-claim avoids.

**avalanche's `PythOracle` is deployed and waiting.** Pyth Lazer has no code on avalanche and is
not currently expected to arrive — but `pythLazer` is an immutable the constructor never calls, so
the oracle starts accepting pushes by itself if Lazer ever ships at its chain-constant address
(deployed with `ALLOW_CODELESS_LAZER`). It is funded (1 gwei) and allow-listed on the factory; a
provider anchored to it halts on read until the first push lands, which is what every feed does
before its first update.

**megaeth's `ChainlinkOracle` is deployed and waiting.** Chainlink documents `0x60fAa7fa…E9EB` as
MegaETH's verifier proxy but has not shipped code there yet; that address is baked as the tag-`0x50`
route (deployed with `ALLOW_CODELESS_VERIFIER`). Verifier routes are ADMIN-mutable (`setVerifier`),
so if the verifier lands at a different address the route is retargeted, not redeployed — and a
codeless verifier cannot leak a bad price: ingestion reverts (the verify call gets no return data to
decode). Unlike avalanche's Pyth lane it belongs **off** the factory allow-list until the verifier is
live and a report verifies end-to-end; the factory's `getOracles` is the authority on what is
currently listed. Do not "fix" hyperevm's config by analogy: Chainlink deploys its verifiers at the
same address on multiple chains, and that very same `0x60fAa7fa…E9EB` **on hyperevm** is a live
`VerifierProxy 2.0.0` that hyperevm's deployed `ChainlinkOracle` routes through.

**xlayer has no Pyth lane.** Pyth Lazer has no code on X Layer, so there is no `PythOracle` and the
`AnchoredProviderFactory` allow-lists the `ChainlinkOracle` alone. The `ChainlinkOracle` verifies
through the same `VerifierProxy 2.0.0` as robinhood, `0xcE73c8ad…36E7`. `ADMIN_ROLE` on the four
X Layer contracts is held by the deployer and by Safe `0xa082…0FAE`. The Safe's address is reserved
on X Layer (same creation parameters) but not yet deployed; once it is live, it revokes the deployer.

**elysium carries only the compressed lane.** Elysium (Kinetiq's Arbitrum Orbit chain, 99901,
settling to HyperEVM, gas in HYPE) has no Pyth Lazer and no Chainlink Data Streams verifier, so it
runs `CompressedOracleV1` and `PriceProviderFactory` only, with no `AnchoredProviderFactory`. Its
deployer gas comes in through the rollup Inbox on HyperEVM (`script/bridge-gas-elysium.mjs`). Its
Alchemy endpoint serves no `eth_feeHistory`, so `deploy-production.mjs` sends legacy transactions
there.

**polygon runs a 10-second future tolerance**, the only chain that does; everywhere else it is 0,
and 0 is the value to prefer. A push that arrives inside the tolerance is accepted on-chain while
both price providers treat any future `refTime` as stale, so the feed is stored and unquotable at
the same time — and the monotonic gate then refuses the earlier-timestamped push that would repair
it. The feed is stuck until block time catches up. Widen it only for a chain whose block timestamps
genuinely run ahead of the pusher, and only by that much.

## Salt versions

The salt column in the table above is current; `script/config/salts.json` is the machine source.

Salt versions are scoped to the deployer key: the guarded salt mixes the sender in, so a version
consumed under one key does not constrain another, and a key rotation restarts numbering at
`production-v1`. Under a given key a version is consumed permanently — CreateX reverts where the
salt's address already has code — so a fresh full release must pick a new `RELEASE_VERSION` and
never reuse one. Because addresses are salted by the version, any later release sits at new
addresses; this file tracks the current addresses only. The machine-readable list of retired
addresses is generated into `script/config/retired-addresses.json`.
`node scripts/regen-retired-addresses.mjs` regenerates it after every redeploy.
`scripts/check-doc-addresses.mjs` gates docs/, examples/, skills/ and README.md against it in CI.

The permissioned salt also settles who can reach these addresses: CreateX's guard binds the salt to
the deployer, so a third party cannot claim "our" address on a chain where it is still empty.
Onboarding chain #11 is therefore a plain release run for that chain under the current salt
versions, which lands the same five core addresses there. Two automated checks back the deploy itself:
`_deploy` refuses already-deployed code it cannot reproduce from local sources with this run's
constructor args (metadata-stripped hash), and `verify-deployment.mjs` reconciles full per-chain
runtime hashes against the pinned ledger in `script/config/codehashes.json`.
