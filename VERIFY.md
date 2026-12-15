# Verifying audit-15bbdb6

The tag `audit-15bbdb6` publishes the contracts at commit `15bbdb6201a8ed07491b160774c5acfa2e2ff101` of our private repository `smart-contracts-poc`. That commit is the version named in:

- **Sherlock collaborative audit, November 2026** (`2026.12.10 - Final - Metric Collaborative Audit Report`, p. 2: "AuditedCommit: 15bbdb6201…")

The public tag is a new commit without the private history, so its own hash is not `15bbdb6`. The `contracts/`
folder is unchanged, though, and git hashes let you prove that without access to the private repo.

## What the two files are

Both are in the `verify/` folder of this tag, next to `verify.py`.

- `commit.raw`: the audited commit object, byte for byte. Its git hash is `15bbdb6…`. It names the commit's root
  tree, its parents, author, signature and message.
- `tree.raw`: the root tree object of that commit, byte for byte. It lists the top-level files and folders with
  their hashes, including `contracts`. It contains names and hashes only, no file contents.

## The check

1. `sha1("commit <size>\0" + commit.raw)` must equal `15bbdb6201a8ed07491b160774c5acfa2e2ff101`, the hash in the reports.
2. `commit.raw` names root tree `0a8e451c84afeece79b02743f8cdebceab121ba0`, and `sha1("tree <size>\0" + tree.raw)` must equal it.
3. In `tree.raw`, the `contracts` entry is `d64e8fa2c5e440371e19b3646ab68e31dd1f71fc`.
4. In the public tag, `contracts/` must hash to the same `d64e8fa2c5e440371e19b3646ab68e31dd1f71fc`.

Because each hash covers the full content beneath it, a match at step 4 means every file in `contracts/` is
identical to the audited code.

## Run it

```bash
git clone --branch audit-15bbdb6 https://github.com/Metricxyz/oracle-contracts.git
cd oracle-contracts
python verify/verify.py .
```

Expected output ends with:

```
OK: contracts/ at this tag is identical to contracts/ in audited commit 15bbdb6201a8ed07491b160774c5acfa2e2ff101
```

Or by hand with git only:

```bash
git hash-object -t commit verify/commit.raw   # 15bbdb6201a8ed07491b160774c5acfa2e2ff101
git hash-object -t tree verify/tree.raw       # 0a8e451c84afeece79b02743f8cdebceab121ba0
git hash-object -w -t tree verify/tree.raw    # stores the tree object locally
git ls-tree 0a8e451c84afeece79b02743f8cdebceab121ba0 contracts   # ... tree d64e8fa2c5e440371e19b3646ab68e31dd1f71fc  contracts
git rev-parse HEAD:contracts              # d64e8fa2c5e440371e19b3646ab68e31dd1f71fc
```

## What is not published

Deployment scripts, internal tooling, CI and examples are left out (`script/`, `scripts/`, `config-ui/`, `contract-registry/`, `handover/`, `AGENTS.md`). Everything else is as in the audited commit, plus this `VERIFY.md` and its `verify/` folder. Only
`contracts/` is claimed identical to the audited commit.

Note: the reports link to `github.com/Metricxyz/smart-contracts-poc`, the private repository. It is not public.
