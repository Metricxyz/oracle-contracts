# Verifying audit-c77460d

The tag `audit-c77460d` publishes the contracts at commit `c77460d49239ce516fcd536e175efd59a632a49b` of our private repository `smart-contracts-poc`. That commit is the version named in:

- **Sherlock collaborative audit, November 2026** (`2026.12.10 - Final - Metric Collaborative Audit Report`, p. 2: "FinalCommit: c77460d492…")

The public tag is a new commit without the private history, so its own hash is not `c77460d`. The `contracts/`
folder is unchanged, though, and git hashes let you prove that without access to the private repo.

## What the two files are

Both are in the `verify/` folder of this tag, next to `verify.py`.

- `commit.raw`: the audited commit object, byte for byte. Its git hash is `c77460d…`. It names the commit's root
  tree, its parents, author, signature and message.
- `tree.raw`: the root tree object of that commit, byte for byte. It lists the top-level files and folders with
  their hashes, including `contracts`. It contains names and hashes only, no file contents.

## The check

1. `sha1("commit <size>\0" + commit.raw)` must equal `c77460d49239ce516fcd536e175efd59a632a49b`, the hash in the reports.
2. `commit.raw` names root tree `c39bdb1f45c853eedbaaa093ad09ae85547e39fa`, and `sha1("tree <size>\0" + tree.raw)` must equal it.
3. In `tree.raw`, the `contracts` entry is `05a7d5cfd8c1648aeb2f38c0338c830b01ebbca7`.
4. In the public tag, `contracts/` must hash to the same `05a7d5cfd8c1648aeb2f38c0338c830b01ebbca7`.

Because each hash covers the full content beneath it, a match at step 4 means every file in `contracts/` is
identical to the audited code.

## Run it

```bash
git clone --branch audit-c77460d https://github.com/Metricxyz/oracle-contracts.git
cd oracle-contracts
python verify/verify.py .
```

Expected output ends with:

```
OK: contracts/ at this tag is identical to contracts/ in audited commit c77460d49239ce516fcd536e175efd59a632a49b
```

Or by hand with git only:

```bash
git hash-object -t commit verify/commit.raw   # c77460d49239ce516fcd536e175efd59a632a49b
git hash-object -t tree verify/tree.raw       # c39bdb1f45c853eedbaaa093ad09ae85547e39fa
git hash-object -w -t tree verify/tree.raw    # stores the tree object locally
git ls-tree c39bdb1f45c853eedbaaa093ad09ae85547e39fa contracts   # ... tree 05a7d5cfd8c1648aeb2f38c0338c830b01ebbca7  contracts
git rev-parse HEAD:contracts              # 05a7d5cfd8c1648aeb2f38c0338c830b01ebbca7
```

## What is not published

Deployment scripts, internal tooling, CI and examples are left out (`script/`, `scripts/`, `config-ui/`, `contract-registry/`, `handover/`, `AGENTS.md`). Everything else is as in the audited commit, plus this `VERIFY.md` and its `verify/` folder. Only
`contracts/` is claimed identical to the audited commit.

Note: the reports link to `github.com/Metricxyz/smart-contracts-poc`, the private repository. It is not public.
