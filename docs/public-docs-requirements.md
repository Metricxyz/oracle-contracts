# Requirements for the public oracle documentation

Internal standard for the documentation published in the public repositories
`Metricxyz/oracle-contracts` (contracts, tests, provider-creation scripts) and
`Metricxyz/mm-pusher-ts` (off-chain publishing and relaying). Those repositories carry no
contributing guide of their own; this file is the reference for anyone editing them.

Part A applies to `oracle-contracts`. Part B adds what is specific to `mm-pusher-ts`; Part A's
rules on correctness, present state, references, voice and commands apply to it as well.

## Part A — `Metricxyz/oracle-contracts`

They govern everything a market maker or integrator reads in `Metricxyz/oracle-contracts`: the
`docs/` tree,
`AGENTS.md`, `skills/*/SKILL.md`, and the NatSpec, comments and test names in `contracts/`,
`script/` and `test/`.

### A1. Correctness

- Every statement matches the code in this repository: function, error and event names,
  signatures, constants, units, who may call what, and whether a failure stalls or reverts.
- Every address, version, runtime hash and on-chain setting a page states is checked against
  the chain.
- The contracts in this repository are the deployed contracts: their runtime matches the
  deployed bytecode with immutables and metadata masked.

### A2. Relevance

- The repository holds the release: contracts, tests, the provider-creation scripts and their
  documentation. Nothing else — no internal notes, CI, formatter configs or agent settings.
- No dead code: no helpers, configuration or templates that serve tooling the repository does
  not contain.
- Every Markdown file lives under `docs/`, except `AGENTS.md` at the root and
  `skills/create-provider/SKILL.md`.
- A page opens by saying what it covers and, where it matters, what to read first. Every page is
  reachable from `docs/README.md`; that index is the only map.

### A3. Present state only

For the reader, the code and the deployment in `docs/DEPLOYMENTS.md` are how
things are and always were. A page therefore contains none of:

- past or future states: earlier builds or addresses, retirements, replacements, redeploys,
  migrations; "now", "no longer", "is live", "waiting", "until X ships", "not yet"; dated
  anecdotes; audit, fix or regression narratives;
- rationale against alternatives the code does not have: "deliberately", "by design",
  "rather than X" where X is not a behavior of this code. A contrast between two real
  behaviors of this code (a read that stalls and a read that reverts) is a fact and stays;
- deployment procedure, salt bookkeeping, or advice to deployers and maintainers.

### A4. Nothing that does not exist

- A page does not point at anything outside this repository — internal tooling, pipelines,
  generators, product features or other Metric documentation — not even to say it is not
  covered. External references are limited to the
  [pusher repository](https://github.com/Metricxyz/mm-pusher-ts) and the official documentation
  of the dependencies the reader uses (Foundry, Pyth Lazer, Chainlink Data Streams, the token
  issuers), linked where the reader needs it and not restated.
- A page does not describe the behavior of contracts that are not in this repository.
- Facts about third parties stay where an integrator needs them to build a feed and to judge
  its risk: the issuer's pause-flag procedure, the Pyth Lazer feed ids that carry the data,
  how those feeds update, what the issuer documents about its own controls. They are stated
  in the present tense.

### A5. One fact, one home

| Fact | Single source | Everything else |
| --- | --- | --- |
| Units, sentinels, freshness rules, read access, the failure reference for the oracles and providers | `docs/oracle-reference.md` | Links to the section; a component page (APP reference, multiplier quickstart, skill) may carry a troubleshooting table for its own errors |
| Production addresses and chain availability | `docs/DEPLOYMENTS.md` | Never inlines an address of this repository's deployed contracts; commands read it from a variable |
| Creation script arguments | the script's own header | Quickstarts link to it |
| Wire formats | `slot-structure.md`, `oracle-packet-structure.md`, `u64x32.md`, `codebook.md`, `relay-payload-format.md` | Link, never restate a bit layout |
| Publishing commands and flags | the [pusher repository](https://github.com/Metricxyz/mm-pusher-ts) | Links; may name a lane, not its flags |

Reference material — a unit table, a bit layout, an error table, a script's argument list —
lives in its single source. A walkthrough may repeat what the reader needs at that step (a unit
next to a command, the variables a block uses, the fields of a value it reads) as long as the
repetition is short and agrees with the source; it does not grow into a second copy of the
reference. Deployed addresses are the exception with no leeway: they appear only in
`docs/DEPLOYMENTS.md`.

These claims recur across pages and use the same words everywhere:

- A valid signature proves who supplied a price. It does not prove that the price is
  economically correct or that someone will keep publishing it.
- A successful transaction can leave a feed unchanged. Verify the stored observation.
- An APP quote is never tighter than its configured reference band, and nothing caps
  how far a source may widen it.
- The reported `referencePrice` is the anchor's own mid; a custom source cannot move it.
- Factory membership (`isProvider`) means the factory tracks the provider, not that it is live.
- A raw oracle read and an executable provider quote are different checks.
- Deployed bytecode or a matching `version()` does not identify the active deployment.
- `CompressedOracleV1`, `PythOracle` and `ChainlinkOracle` are registrationless: there is no feed
  registration; a `MultiplierOracle` feed is created with `createFeed`. Pool read registration
  for Pyth and Chainlink is a separate step.
- Feed identities on `CompressedOracleV1`, `PythOracle` and `ChainlinkOracle` carry no token
  metadata; the feed's economic meaning must match the provider's declared token pair.

### A6. Voice

- Neutral and procedural. Instructions are imperative; statements about the system are in
  the present tense.
- No persuasion, reassurance or self-assessment: no "honest", "true", "simply", "just",
  "of course", "load-bearing", "recommended", no superlatives.
- A limit is stated as a fact together with its consequence: what the reader must do
  because of it.
- Headings say what the section is about. Layout (line width, diagram style) follows the
  surrounding pages; it is not a correctness criterion.

### A7. Commands, examples and numbers

- Every block runs as written from the repository root, or the block changes directory.
- Inputs come from named variables, guarded at first use: `: "${RPC_URL:?Set the RPC URL}"`.
  No placeholder addresses, no values copied from another chain.
- Each block is followed by its expected result and by what the reader checks when the
  result differs.
- Every command was run, or it is a read-only call whose signature was checked against the
  current ABI.
- Every quantity carries its representation on first use in a page: E8 mid, spread as a
  fraction × `1e6` (0.01-bps units), `1e18` fractions for margins and multipliers,
  confidence × `10_000`, Q64.64 quotes, milliseconds in storage against seconds in
  `price()`. `65535` is a sentinel, never a percentage.

### A8. Code comments and tests

- NatSpec, comments, assertion messages and test names follow A1–A6.
- A comment change in a deployed contract is proven comment-only: the metadata-stripped
  bytecode of every contract is identical before and after.

### A9. Definition of done

A documentation change is done when:

1. Every relative link and anchor resolves.
2. The test suite passes, `forge fmt --check` is clean, and the contracts still match the
   deployed bytecode.
3. Every address, hash and on-chain setting the change states was re-checked on-chain.
4. The recurring claims in A5 appear in their canonical wording, and no fact from
   A5 is duplicated outside its single source.
5. The index in `docs/README.md` lists every page in the tree.
6. An independent review pass against A1–A7 finds no defect; findings that were
   rejected are recorded with the reason in the change description.

## Part B — `Metricxyz/mm-pusher-ts`

### B1. Purpose and boundary

- The repository is the off-chain side of the release: publishing prices to `CompressedOracleV1`
  and relaying signed Pyth Lazer updates and Chainlink Data Streams reports to `PythOracle` and
  `ChainlinkOracle`, as deployed in `oracle-contracts`.
- No other lanes. `MultiplierOracle` ingests no updates, so the pusher neither covers nor
  mentions it.
- No contract sources, only the vendored build outputs the demo needs.

### B2. Self-contained

- No dependency on private repositories: no submodules, npm packages or paths to them in tests,
  the demo or CI.
- Contract outputs are committed copies (demo ABI and bytecode, `codebook.json`, the four
  format pages, the deployment record's oracle rows), pinned to the `oracle-contracts` commit
  recorded in `demo/artifacts/SOURCE.json`.
- The copies change only through `npm run sync:contracts`; `--check` reports drift.

### B3. Single source: `oracle-contracts`

- Addresses, formats and the codebook come only from `oracle-contracts`, never from
  `smart-contracts-poc`.
- The pusher carries its own example configuration (`.env.example`, or `config.example.yaml`)
  with the current deployment as the defaults, so a fresh checkout targets the live contracts
  without further setup. Those defaults match `oracle-contracts/docs/DEPLOYMENTS.md`; the sync's
  `--check` verifies them against that file, so a change to the shape of its oracle rows is
  coordinated with the pusher first.
- The vendored artifacts are built from the same code as the deployed contracts.
- `docs/{u64x32,codebook,slot-structure,oracle-packet-structure,relay-payload-format}.md` are byte-for-byte copies
  of the `oracle-contracts` pages and are never edited in the pusher. Those pages therefore
  link only to each other and name no repository paths, also in `oracle-contracts`; a fix lands
  in `oracle-contracts` and the pusher re-syncs. The pusher's code links headings in them, so a
  heading rename is coordinated with the pusher first.
- No list of retired addresses: CI checks the documented addresses against the deployment rows.

### B4. One fact, one home

- Deployed addresses appear only in the example configuration; scripts read them from the
  environment (or the config) and the docs do not repeat them.
- Each script's arguments and environment variables are documented in that script's header;
  README and skills link there.
- Wire formats are described only in `docs/`; code and skills link to those pages.

### B5. Safety

- Keys come only from the environment; they are never printed, logged or shown in examples.
  Demo anvil keys are labelled as demo keys where used.
- Anything that sends a transaction runs as a dry run by default and sends only with an
  explicit flag.
- CI runs gitleaks; `.env.example` holds no real secrets or tokens.

### B6. Licenses

- Every vendored artifact's license is recorded in `SOURCE.json`.
- An artifact licensed `UNLICENSED` is not redistributed unless redistribution is permitted.

### B7. Quality

- CI is green: `fmt:check`, `typecheck`, `npm test`, the documented-address check,
  `npm run demo`, gitleaks.
- Live tests (`test:live`) run only on request and are not part of CI.
- Node >= 22; dependencies pinned in `package-lock.json`.
- Commands and variables in `skills/*/SKILL.md` match the scripts (`test/skills.test.ts`).

### B8. Definition of done

1. `npm run sync:contracts -- --check` against the current `oracle-contracts` reports no drift.
2. CI is green and `npm run demo` passes locally.
3. Every address matches `DEPLOYMENTS.md`; every command was run or its signature checked
   against the ABI.
4. An independent review pass against B3, B4 and A1–A7 finds no defect.

## Review tooling

The independent review pass is run with Codex on `gpt-6.1-sol` through the ChatGPT app CLI
(`codex exec -s read-only -m gpt-6.1-sol -c model_reasoning_effort=high`), which accepts that
model on a ChatGPT login.
