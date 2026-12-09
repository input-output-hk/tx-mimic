# 🤖 Lessons learned — tx-mimic

Resolved gotchas, false starts, and fixes. Append-only: correct with a dated note, never a silent rewrite. Newest first.

---

## 2026-12-09

### A Nix package's tests see only its fileset, and `builtins.fetchGit` follows the builder's git config

🤖 Two failures in Brian's first image build after the 2026-12-09 review fixes. (1) The new test that ties `PlanConfig::default` to `data/musashi-pparams.json` passed under `cargo test` in the checkout and failed in `nix build` with "No such file or directory": [nix/tx-mimic.nix](../nix/tx-mimic.nix) builds from a `lib.fileset` of `Cargo.*`, `crates/` and `data/poc/` only. A test that reads a new file needs that file added to the fileset, and `cargo test` in the checkout cannot catch the omission. (2) `builtins.fetchGit` of `https://github.com/…` asked for Brian's SSH key: it runs the user's `git`, which applies a `url."git@github.com:".insteadOf` rewrite from their git config, so a user without SSH access to GitHub (or without the key at hand) cannot build. Fixed with `fetchFromGitHub` (an HTTPS archive download checked by hash, no git), and `scripts/txflow.sh` downloads the same archive with `curl`.

### GitHub's compare status describes the second commit relative to the first

🤖 `check-packaging.sh` checked that the pinned txflow commit is on `main` with `GET /repos/…/compare/REV...main` and accepted `identical` or `behind`. The status describes `main` relative to `REV`: `ahead` when `main` contains `REV` and more, `behind` when `REV` is not on `main` but ahead of it. So the check accepted only the case it should reject, and passed in practice only because the pin was `main`'s latest commit (`identical`). It would have failed as soon as `main` moved on (`v0.4.0...main` is `ahead`; `main...v0.4.0` is `behind`). Fixed: accept `ahead` or `identical`, with explicit parentheses around each `test -o` pair. Found by the 2026-12-09 review.

### A gate that estimates a run's length must use the plan's schedule, not the settings

🤖 The quiet-window gate and the Conway era guard budgeted the start delay, `DURATION`, `LAG` and a margin. The plan's schedule is longer: the workload starts one lag after the setup releases, and the clean-up runs in levels one lag apart (three for 8,000–10,000 transactions). With a 5-minute lag a run's last release came about 15 minutes after the gate's estimate (2,400 s against 2,100 s of schedule for 8,000 `plutus-squared` transactions over 20 minutes), so the clean-up could land in the next load. The gate now makes a trial plan and reads its `schedule_end_ms`; the era guard reads the real plan's. On 2026-12-08 I had documented "at most 95 minutes" from the same wrong arithmetic; 80 is right.

## 2026-12-05

### The mempool census cannot see competing load once our own transactions fill the mempool

🤖 Run `x6-praos` reported "others' transactions up to 0% of capacity (census)", yet the chain (kleioscan's block and transaction lists) shows another party's 13,625-byte transactions filling about a quarter of block space during the run. The census samples our own node's mempool; once our transactions fill it, others' cannot enter it, so they never appear there. They still compete for space in the block producers' mempools. A census figure of 0% from others therefore means "none seen locally", not "none on the network", whenever our share is near 100%. Check the chain for competing load (a db-sync or kleioscan query over the run's slots) before attributing a backlog to our own rate.

## 2026-12-02

### Read a weekly release's notes before pinning it: a release can be withdrawn in place

🤖 The newest Musashi node release, `rc-2026w48`, was the newest tag on GitHub and above Musashi's `MinNodeVersion`, so `bash scripts/bump-musashi-node.sh` pinned it. Its notes, edited after publication, began with a `> [!CAUTION]` callout: incompatible with the plutusv4 sub-transactions used on Musashi, "Run `2026w47` or await `2026w49`". The script printed the notes only after changing the pin, and the pin was reverted by hand. Neither the tag list nor `MinNodeVersion` shows such a warning. Fix: the script now reads the notes first and refuses a release whose notes carry a CAUTION callout unless `FORCE=1`. The callout convention is the maintainers' habit, not a promise, so still read the notes it prints.

## 2026-11-25

### Name a pod so it cannot collide with containers you did not create

🤖 The first host run of `bash deploy/play.sh` (D25) terminated the agent's own claude-env container. That container was named `leios-txgen`, after the repository, and so was the pod in [deploy/leios-txgen.yaml](../deploy/leios-txgen.yaml). Podman pods and containers draw on the host's names, and `podman kube play --replace` tears down whatever already holds the names it is about to use, without asking. The exact path inside Podman (pod name against container name) was not confirmed ❓🤖 **SCRUTINY**; the effect was. Fixes: the agent's container now runs as `leios-txgen-env`, and `deploy/play.sh` refuses to run when a container outside the `leios-txgen` pod is named `leios-txgen`, `leios-txgen-node` or `leios-txgen-txgen`. In general, check a name's owner before a `--replace` or `--force` command that acts on it, and do not give a deployment the same name as the repository: development containers are often named that way too.

## 2026-11-24

### Haskell's `showFFloat` and Rust's `{:.N}` round differently

🤖 Found while porting txgen to Rust (D24). Rust's `format!("{x:.4}")` rounds the exact binary value. Haskell's `showFFloat (Just 4) x` takes the shortest decimal that reads back as `x` and rounds that, with a tie going to the even digit (GHC's `roundTo`). It also keeps the minus sign of a negative value that rounds to zero (`-0.0000`). So 58.84175 prints as 58.8418 in Haskell and 58.8417 in Rust, while 2.75485 prints as 2.7548 in both. A port whose output must match byte for byte needs its own formatter (`crates/txgen/src/fixed.rs`). With Rust's default formatting, 1 of the 71 comparison cases differed (the 40,000-transaction plan). With a half-up formatter, the first fix tried, 15 differed. Only ties-to-even on the shortest decimal matched all 71.

### Compare stdout and stderr separately when diffing two programs

🤖 Capturing `prog > out 2>&1` for two implementations made identical reports look different: the stderr status line interleaved with stdout at a different byte offset in each run. Redirect each stream to its own file and compare them separately.

## 2026-11-23

### Never edit a bash script while it runs: bash reads the file as it goes

`scripts/run-batch.sh` failed 20 minutes into a test batch with `syntax error near unexpected token ')'` at a line that parses fine (`bash -n` passes). bash reads a script from the file incrementally, by byte offset, as it executes. Inserting three lines earlier in the file during the run shifted the remaining text, so bash resumed mid-line. Steps 1–5 had already run, including submission. The fix: put the body in a `main` function and end with `main "$@"; exit`, so bash parses the whole file before running any of it. Until a script does that, do not edit it while any run of it is in progress, including one on the host.

### When another solver re-solves your target, plan a fixed point

txgen picks burner execution units that txflow's burner can reach, but txflow's `Calibration::solve` starts again from the requested units. Rounding a target down to a reachable point can admit a cheaper solution: one row's point needed 3 hashes, but at the rounded-down memory 2 hashes also fit, so txflow measured 14k fewer steps than planned (27 of 3,387 runs). Re-applying the planner's solver until the point no longer moves fixed it (0 of 3,387). Test idempotence (`burnerCost (burnerCost x) == burnerCost x`) and confirm against the builder's measured values (the manifest's `cost.measured`).

### txflow's "the experiment needs N" is a first-iteration figure

When offered funds fall short, `plan_funding` (`crates/txflow/src/materialise.rs`) reports the need computed with a fee reserve for *one* funding transaction. The converged requirement reserves one maximum fee per funding transaction (21 at 10k transactions), so the message understates it by about 17 tADA there. Verify a funding bound by materialising at the bound and just below it, not by comparing it with the error message.

### Validate at the largest scale you will run, not only at a convenient one

Phase 2 passed every check at 2,000 and 10,000 transactions and then failed at 100,000 in two ways. (1) An average per-entry byte cost, fitted on small asset ids, undershot once asset names had six digits, and txflow rejected a padding target below the natural size. The fix computes entry bytes exactly. (2) Funding grew superlinearly (1,794 sources at 10,000 over 1 hour, 39,182 at 100,000 over 1 day): over a day, chains hit the depth cap and token outputs accumulate, effects too small to see in an hour. Run the full-scale plan through the real builder ([scripts/txflow-offline-check.sh](../scripts/txflow-offline-check.sh)) before calling a phase done.

### Remove known overhead before judging fidelity: it can hide an error of the opposite sign

txgen's size check first failed because txflow adds 67–107 bytes of mandatory attribution metadata to every transaction, so built transactions looked too large. Measuring that overhead exactly from the CBOR ([src/Leios/TxGen/Manifest.hs](../src/Leios/TxGen/Manifest.hs)) and subtracting it showed the opposite problem: txflow's transactions are leaner than mainnet's (enterprise addresses, one signature), and most unpadded ones were 25–100 bytes *under* their mainnet size. Two errors of opposite sign had partly cancelled. Once the overhead was accepted, the fix was to pad to mainnet size plus the overhead. Measure every known, accepted overhead exactly and remove it, then judge what remains. A partly cancelling pair of errors looks like a smaller single error.

### txflow: the specification is ahead of the code; test against the binary, not the spec

txflow's `specs/data-model.md` (format version 0) describes features the code does not yet implement, and the code enforces limits the spec states in prose. Found by running `txflow check` and `materialise` on txgen plans (vendor/txflow at `5c0b0c2`):
- **No `datum` on outputs.** `crates/txflow-core/src/ir.rs` rejects unknown fields ("No datums"), although the spec lists `datum`.
- **No `validators`.** The spec itself marks them "not built yet" (§3); only the burner (`cost`) exists.
- **Metadata capped at 8,192 encoded bytes per transaction**, which is txflow's own rule, not the ledger's.
- **Schedule offsets capped at one hour** (`MAX_OFFSET_MS`, spec §5), and **200,000 sends per schedule** (code only).
- **`pad_bytes` overshoots its target by up to 70 bytes**, because padding goes in 64-byte metadata chunks. A target near `maxTxSize` fails materialise with "exceeds the maximum transaction size".
- **`pad_bytes` must exceed the transaction's natural size**, or materialise rejects it.
- **No submission command.** The CLI has `check`, `expand` and `materialise`; submission lives in txflow's site and relay bridge.

Fixes are in [design-history.md](design-history.md) D16. Validation: `bash scripts/txflow-offline-check.sh PLAN.yaml`.

### txflow's built transaction sizes follow a simple linear model

For phase-1 transactions (one key, enterprise addresses), txflow's built size before padding is 227.1 + 36.1 × inputs + 39.0 × outputs + 6.2 × [validity start] + 1.011 × metadata bytes + 5.9 × [has metadata], with every residual within 2.6 bytes (106 transactions). The first guess (70 bytes per output, assuming Shelley base addresses) overestimated a 61-output transaction by 1,986 bytes. Calibrate size models against the builder you will actually use. The rounded-up model is `naturalSizeEstimate` in [src/Leios/TxGen/Plan.hs](../src/Leios/TxGen/Plan.hs).

### Patching a submodule: change a scratch clone, export with format-patch

Edit a clone of the submodule (never the submodule itself), run the upstream project's own CI checks there (for txflow: `cargo fmt --all --check`, `cargo clippy --workspace --all-targets -- -D warnings`, `cargo test --workspace --no-fail-fast`), commit with a neutral author and no trailers, `git format-patch` into `patches/txflow/`, then `bash scripts/apply-txflow-patches.sh`. Sharing `CARGO_TARGET_DIR` with `vendor/txflow/target` avoids a second full build. A raised limit can break a test that exercises the limit: raising `MAX_SENDS` made txflow's cap test allocate 10 million sends, so that change was dropped.

### db-sync queries: aggregate child tables by per-transaction lookup, never by CTE join over the whole table

**Symptom.** A query sampling 5,000 transactions and aggregating their inputs and outputs in CTEs (`WHERE tx_in_id IN (SELECT id FROM sample) GROUP BY …`, then joined) failed with `invalid page in block … of relation …` on a corrupt `tx_out` page that no sampled transaction used. An earlier all-in-one `EXISTS` query also timed out at 5 minutes on one epoch.

**Mechanism.** PostgreSQL's planner does not know the sample is small, so it chose merge joins that walk all of `tx_in` and `tx_out` (tens of GB) in index order. That is slow, and it reads every heap page, including corrupt ones.

**Fix.** Express per-transaction aggregates as `CROSS JOIN LATERAL (SELECT … WHERE child.tx_id = s.id)`, which forces an index lookup per sampled transaction. For tables with no index on the consuming transaction (`redeemer.tx_id` and `reference_tx_in.tx_in_id` on this instance), scan once, filtered to the sample into a `MATERIALIZED` CTE, then do lateral lookups from those rows.

**Validation.** `EXPLAIN (COSTS off)` on the rendered query: every `tx_in` and `tx_out` scan line must be followed by an `Index Cond`, and the only `Seq Scan` lines should be on the tables that lack an index. See [sql/tx_shape.sql.in](../sql/tx_shape.sql.in).

### Temporary tables need a read-write transaction; use MATERIALIZED CTEs instead

`CREATE TEMP TABLE` fails under `default_transaction_read_only=on` ("cannot execute CREATE TABLE in a read-only transaction"). `BEGIN READ WRITE` would allow it, but the configured role can write 75 of 79 db-sync tables, so that would drop our only guard. `WITH … AS MATERIALIZED (…)` gives the same "select once, join many times" behavior read-only.

### Deterministic sampling in PostgreSQL: rank by a seeded hash

`TABLESAMPLE … REPEATABLE (seed)` depends on physical page layout, which changes as db-sync appends and vacuums; `setseed()` + `random()` depends on scan order. `ORDER BY md5(seed || encode(tx.hash, 'hex')) LIMIT n` depends only on the seed and the chain. Verified 2026-11-23: two runs of the extraction script gave byte-identical gzipped output (`gzip -n` omits the timestamp).

### GHC 9.12.4 panic building ghcide 2.13.0.0 (nixpkgs 26.05)

GHC panics (`GHC/Core/Subst.hs:196`, implicit-parameter dictionaries `$dIP_*`) while compiling ghcide's profiling objects. Disabling library profiling for ghcide alone then breaks its reverse dependencies ("Perhaps you haven't installed the profiling libraries for package ghcide"). Fix: disable profiling for ghcide, hls-test-utils, and haskell-language-server together. Details and removal criteria are in the WORKAROUND comment in [flake.nix](../flake.nix).

### `pkill -f PATTERN` can kill the shell that runs it

2026-11-24 (🤖). `pkill -f 'run-batch.sh batch-lag60'; …` inside a `bash -c` command killed that very shell, whose own command line contained the pattern, before it reached the remaining commands (exit 144). Fix: collect PIDs with `ps -eo pid,args | awk '/PATTERN/ && !/awk/ {print $1}'` and `kill` those, or use a pattern the shell's own command line does not contain (for example `pgrep -f '[r]un-batch.sh'`).
