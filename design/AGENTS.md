# 🤖👱 AGENTS.md — tx-mimic

Primary context for working in this repository. Read this first.

> [!TIP]
> 2026-12-09: archived. This is the design-phase version, written for one maintainer working with LLM agents in a sandboxed container; its approvals, container limits and commit rules applied to that setup. It moved here from the repository root with the other design documents when the project was handed to the engineering team. The current instructions are the root [AGENTS.md](../AGENTS.md); paths below are as they were before the move (design-history.md, journal/, analysis/ and spikes/ are now under design/, and the two on-chain comparisons are in scripts/).

## 🎯 Purpose

Build a **transaction (tx) generator that reproduces the statistical shape of Cardano mainnet tx traffic**, for driving Leios prototypes, testnets, and benchmarks with realistic load rather than uniform synthetic load. It was called leios-txgen until 2026-12-04 (D28). It is written in Rust (`crates/tx-mimic`; D24, 2026-11-24), after a first implementation in Haskell (D13), which was retired once the Rust version reproduced it byte for byte.

The generator must respect, jointly:

1. **Size distribution** — serialized tx size in bytes.
2. **Plutus distribution** — whether a tx runs scripts, how many, which Plutus language versions, script sizes (including reference scripts), and execution units (memory and CPU steps).
3. **Input/output structure** — counts of inputs, outputs, reference inputs, collateral inputs, and the presence of minting, certificates, withdrawals, metadata, and multi-asset values.
4. **Temporal intermittency** — tx arrivals are bursty and uneven (*mura*, Japanese for unevenness), not a steady Poisson stream. Inter-arrival times, per-slot and per-block counts, and their autocorrelation must survive into the generated load.

The **workload model is a table of tx characteristics** extracted from mainnet with [cardano-db-sync](https://github.com/IntersectMBO/cardano-db-sync) Structured Query Language (SQL) queries. The generator samples from that table; it does not hard-code distributions.

Deliverables: the generator, the db-sync extraction queries, an Open Container Initiative (OCI) image built by Nix, and a Podman kube file (`podman kube play`) to deploy it.

## 🧭 Task mode and methodology

The effort starts in **discovery** mode and moves to **delivery** mode (the distinction from [lessons-learned-bwb](https://github.com/bwbush/lessons-learned-bwb)):

- **Discovery** — which characteristics matter, which db-sync queries capture them, how to model temporal intermittency, and what "faithful enough" means. Rejected approaches are yield, not waste; record them.
- **Delivery** — the generator, the image, and the deployment. Here rework, waiting, and unfinished work are real costs.

Say which mode a piece of work is in when it is not obvious. Methodological background, including the Toyota Production System (TPS) vocabulary used here, is in [lessons-learned-bwb](https://github.com/bwbush/lessons-learned-bwb) (`AGENTS.md`, `lessons/nix-flakes.md`, `lessons/podman.md`, `lessons/leios.md`); read it with `gh api` because it is not mounted.

### Statistical ground rules

These are the load-bearing modeling decisions. Changing one is a design decision that goes in `design-history.md` with its rationale.

- **Sample whole rows, not independent marginals.** Size, script use, and input/output counts are strongly correlated (a large tx is usually a script tx with many inputs). Sampling each column independently destroys the joint distribution. The unit of sampling is a row of the characteristics table.
- **Temporal structure is modeled separately from tx shape, and explicitly.** Candidates: resampling contiguous blocks of the empirical arrival series (block bootstrap), an empirically fitted rate process, or replaying a time-shifted mainnet arrival trace. Plain Poisson arrivals are the null model to compare against, not the answer. Whether tx shape depends on arrival intensity (for example, bursts dominated by a single dApp's script txs) is a discovery question; test it before assuming independence.
- **Provenance travels with every table.** Each extracted table records the query file and its git revision, the db-sync schema version, the network, the slot or epoch range, and the extraction date. A table without provenance is not a valid input.
- **Validation is part of the pipeline, not a later check.** The generator ships with a fidelity check that compares generated traffic against its source table (marginals, key joint relationships, inter-arrival statistics) and reports the distances. "Done" means that check passes, not that the code compiles.
- **Invent no data.** Do not fill a missing distribution with a plausible-looking guess. If a characteristic cannot yet be extracted, say so and leave it out, or mark the stand-in clearly with ❓🤖 **SCRUTINY**.
- **Keep source units.** Store lovelace, bytes, slots, and execution units as integers in their native units; convert only for display.

### Generating valid transactions

Mimicking characteristics is not enough — generated txs must be **valid on the target network** (a Leios testnet or a local devnet), which constrains what can be copied from mainnet. In particular, a tx cannot reuse mainnet UTxOs (unspent transaction outputs) or mainnet scripts' datums blindly. The generator must manufacture its own UTxO supply and its own scripts whose size and execution-unit budgets match the sampled row. How faithfully that is possible (for example, synthesizing a script that consumes a target number of execution units) is an open discovery question; record what is matched exactly, approximately, or not at all.

## 📚 Related work

Read these before designing something they already solve. Access them with `gh`; they are not mounted.

Surveyed 2026-11-23 (🤖, from the repositories' files via `gh api`; re-check before relying on version numbers):

- [input-output-hk/txflow](https://github.com/input-output-hk/txflow) — **Rust** (Pallas). Declarative YAML specs of tx graphs (chains, conflict sets, fan-out) and per-relay release schedules on the Leios Musashi testnet; builds Conway txs offline and re-encodes them for the Dijkstra era (`specs/research.md` D2). Two ideas worth borrowing: a **"burner" validator whose CPU/memory cost is set by a loop count in the redeemer** (`crates/txflow/src/burner.rs`, `specs/research.md` D8), which is one route to matching sampled execution units; and its design note on importing from db-sync (`specs/research.md` D7). It contains no SQL and no characteristics table.
- [input-output-hk/leios-tools](https://github.com/input-output-hk/leios-tools) — **Rust**. N2N (node-to-node) TxSubmission with random-byte bodies and Poisson arrivals (`net-rs/net-cli/src/submit.rs`); simulator tx generator (`sim-rs/sim-core/src/sim/tx.rs`). `data/simulation/config.default.yaml` carries a log-normal size distribution (μ = 6.833, σ = 1.127) and exponential inter-arrival parameters of unstated provenance — a baseline to compare our extracts against, not a source of truth.
- [IntersectMBO/cardano-cli](https://github.com/IntersectMBO/cardano-cli) — the reference for building, balancing, and signing txs with `cardano-api`. It was the build template while the generator was Haskell (D13); since D24 and D25 nothing here builds against it.
- cardano-node `bench/tx-generator` (Haskell; script vocabulary in `Cardano.Benchmarking.Script.Types`) and `bench/tx-firehose` on the `leios-prototype` branch — the closest Haskell relatives. Read them before writing submission code.
- [IntersectMBO/cardano-db-sync](https://github.com/IntersectMBO/cardano-db-sync) — the schema the extraction queries run against (`doc/schema.md`; tables `tx`, `tx_in`, `tx_out`, `reference_tx_in`, `collateral_tx_in`, `redeemer`, `script`, `ma_tx_mint`, `tx_metadata`, `block`).

Open question: whether the Leios testnet needs the `leios-prototype` branch's `cardano-api` (Dijkstra era) rather than the CHaP release. Settle it before writing tx-construction code.

> [!TIP]
> 2026-12-09: settled long since. tx-mimic builds no transactions itself; txflow builds Conway transactions and re-encodes them for Dijkstra (D24, D25, D27), so neither `cardano-api` is used.

## 📂 Repository blueprint (planned)

Create a directory when its first real file arrives; do not scaffold empty ones.

- `flake.nix`, `flake.lock` — development shell now; package, image, and checks outputs as they are earned.
- `AGENTS.md` (this file), `CLAUDE.md` — agent operating instructions.
- `design-history.md` — dated decisions with rationale **and the alternatives considered**. Append-only.
- `lessons-learned.md` — resolved gotchas, false starts, and fixes. Append-only; correct with a dated note.
- `journal/` — dated, low-friction log of what was done and observed, one file per month (`journal/YYYY-MM.md`), newest first. Append-only. This is the intake for status reporting.
- `facts.md` — planned, not yet written: canonical constants (pinned versions, network magic numbers, protocol parameters relied on, table schema version). Until it exists, the pins live in [nix/](../nix/), Musashi's protocol parameters in [data/musashi-pparams.json](../data/musashi-pparams.json), and the planner's built-in values in `PlanConfig::default` ([crates/tx-mimic/src/plan.rs](../crates/tx-mimic/src/plan.rs)), which a test ties to that snapshot.
- `sql/` — db-sync extraction query templates (`*.sql.in`), one per table, each with a header comment stating what it extracts and which db-sync schema version it targets. `scripts/` holds the bash scripts that render and run them (`bash scripts/extract-tx-shape.sh …`).
- `data/` — extracted characteristics tables (`*.tsv.gz`) with YAML provenance sidecars, and timing specs (`timing.yaml`, hand-editable, provenance embedded; D10). Small datasets are committed, starting with the 5,000-transaction proof-of-concept sample in `data/poc/` (about 240 KB; Brian, 2026-11-23). Ask before committing a large extract.
- `analysis/` — exploratory discovery scripts (Python) behind design decisions, with [analysis/README.md](analysis/README.md) mapping each to its journal entry. Their input (`analysis/data/`) is regenerated by `bash analysis/extract-blocks.sh` and git-ignored.
- `Cargo.toml`, `crates/tx-mimic/` — tx-mimic in Rust (executable `tx-mimic`; D24): `cargo build --release -p tx-mimic`, `cargo test -p tx-mimic`; usage in [README.md](../README.md). txflow is not part of the workspace: it is built at the release pinned in [nix/txflow.json](../nix/txflow.json), by Nix or by `bash scripts/txflow.sh` (D27). The original Haskell package (`src/`, `app/`, `test/`, `tx-mimic.cabal`) was removed on 2026-11-24 (D25); it is in git history.
- `nix/` — Nix packages (tx-mimic, txflow at its pinned release, the batch scripts with their data, the pinned Leios-prototype node), the two images (D25), and `nix/musashi/`, Musashi's network files as of the last `bash scripts/bump-musashi-node.sh`.
- `deploy/` — the Podman kube file (`tx-mimic.yaml`: the Musashi node and the tx-mimic toolbox in one pod), `play.sh` and `create-secret.sh` (D25).
- `spikes/` — throwaway programs that settle one technical question each (for example `spikes/n2c/`, D23), each with a README stating the question and its answer. Not part of the build.
- txflow is no longer vendored (D27, 2026-12-04): our N2C submitter and mempool command were merged upstream and released as txflow v0.4.0, pinned in [nix/txflow.json](../nix/txflow.json); the submodule (D15) and `patches/txflow/` are in git history. Changes to txflow go upstream as pull requests to [input-output-hk/txflow](https://github.com/input-output-hk/txflow), from a fork (Brian has no push rights there), and only when Brian asks; Will Wolff (`will-break-it`) reviews and merges. txflow's CI rejects commits, branch names and titles with co-author or session trailers, "generated by" lines or emojis; author commits as `tx-mimic <tx-mimic@users.noreply.github.com>`. To move the pin, set `version` and `rev` to a new release tag, or, for a merged change not yet released, to a commit on txflow's main with `version` `<last release>-unstable-<date>` (Brian, 2026-12-07); set `hash` to the commit's archive hash (`nix-prefetch-url --unpack https://github.com/input-output-hk/txflow/archive/REV.tar.gz`, converted with `nix hash convert --to sri`, or the hash a failed build reports); and run `bash scripts/check-packaging.sh`, which checks the rev in either form and recomputes the hash.

"Append-only" means existing entries are never rewritten; corrections go in as a dated `> [!WARNING]` callout at the point of error and supersessions as a `> [!TIP]` pointing forward.

## 🛠️ Engineering conventions

### Rust

- tx-mimic builds with `cargo` inside the Nix dev shell. Before handing over a change: `cargo fmt --all --check`, `cargo clippy --all-targets -- -D warnings` and `cargo test`, the same checks txflow's CI runs.
- Keep the sampler and the temporal model **pure and seedable**: the same seed and table give the same tx sequence. IO (reading tables, talking to a node) lives at the edges. The random number generator is SplitMix64 as in Haskell's `splitmix` (`crates/tx-mimic/src/random.rs`), which is why the Rust and Haskell versions plan identically.
- Tests: unit tests for parsing; property tests over random tables and seeds for invariants such as "every generated tx balances" (`crates/tx-mimic/src/plan/tests.rs`); and the fidelity check as a test against the committed proof-of-concept table.
- A change to the planner's output states whether plans change for the same inputs and seed, and why. Do not reformat unrelated code in a functional change.

### SQL and data

- Queries are read-only. Never run anything that writes to a db-sync database.
- Connection details live in `dbsync.env` (git-ignored), created from [dbsync.env.example](../dbsync.env.example) and loaded with `source dbsync.env`. It sets libpq variables (`PGHOST`, `PGDATABASE`, …) and `PGOPTIONS` that make every session read-only with a statement timeout. Never commit it, print `PGPASSWORD`, or copy credentials anywhere else.
- Agents are authorized (Brian, 2026-11-23) to run read-only queries against the db-sync instance configured in `dbsync.env`.
- Before running an expensive query, estimate its cost (`EXPLAIN`) and bound it by slot or epoch range. Queries may run up to **6 hours** each (Brian, 2026-11-23); run long ones in the background and set `SET statement_timeout = '6h'` explicitly in the script rather than relying on the session default.
- ⚠️ **RISK: the configured db-sync role has INSERT, UPDATE, or DELETE rights on 75 of 79 public tables** (checked 2026-11-23). The read-only session default in `PGOPTIONS` is the only guard. Never open a `BEGIN READ WRITE` transaction to get a temporary table; use `WITH … AS MATERIALIZED` instead.

### Nix, image, and deployment

- Follow the flake practices in lessons-learned-bwb `lessons/nix-flakes.md`: every non-obvious package in the dev shell carries a comment naming its consumer and purpose; deliberate omissions are recorded in place; inputs are pinned and `flake.lock` updates are their own commits with a stated reason.
- Images are built with `dockerTools.streamLayeredImage` ([nix/images.nix](../nix/images.nix); D25), include `cacert` with `SSL_CERT_FILE` set, carry OCI labels, and are **stateless by construction**: signing keys (a Podman secret), the node's chain database (a named volume), the node socket and run output are mounted in. The proof-of-concept tables and Musashi's network files are packaged, as defaults that a mounted file or directory overrides.
- The Musashi node follows the latest weekly release, pinned by hash and moved by `bash scripts/bump-musashi-node.sh` (D25). Commit a bump on its own, after reading the release notes it prints.
- Before handing over a packaging change, run `bash scripts/check-packaging.sh`: the txflow pin and lock-file copy, the network files, and the Nix, shell, Python and kube lint that the container can do. On the host, `nix flake check` runs the lint again and builds everything (D26).
- Runs need no db-sync (D26): `run-batch` gates on a quiet network (`QUIET_WINDOWS`, `MEMPOOL_MAX_PCT`) and writes `report.txt` from its own logs. The db-sync comparisons (`onchain-timing`, `onchain-shape`) are optional extras for block-level questions.
- The kube file targets `podman kube play`. Brian manages containers with Podman and `podman-tui` and prefers them to systemd or NixOS services.
- Images cannot be built or run inside this container (see below); building and `podman kube play` are host-side steps. Write the recipe; ask Brian to run it.

## 📝 Writing conventions

- American English spelling.
- Do not hard-wrap Markdown prose; one paragraph or bullet per line.
- Define every acronym at first use in each document.
- Link other documents with Markdown links rather than bare backticked names.
- Plots and diagrams use a colorblind-safe palette ([Okabe-Ito](https://jfly.uni-koeln.de/color/)); never use red/green as the sole distinguisher.
- Mark unverified quantitative claims with ❓ **SCRUTINY** (human) or ❓🤖 **SCRUTINY** (LLM-assisted).
- Provenance markers on journal entries and design documents: 🤖 (LLM-generated, human-reviewed), 🤖👱 (LLM-drafted, human-refined), 👱🤖 (human-drafted, LLM-refined), unmarked (human only).

## 🖥️ Environment and container limits

You are running in a rootless Podman container built by [functionally/claude-env](https://github.com/functionally/claude-env); the canonical statement is its [LIMITS.md](https://github.com/functionally/claude-env/blob/main/LIMITS.md). The host's Nix store and profiles are mounted **read-only**, there is no Nix daemon socket, all capabilities are dropped, and privilege escalation is disabled. The shell environment is a **snapshot**: `gen-dev-env.sh` runs `nix print-dev-env` on the host and writes `dev-env.sh`, which `exec.sh` sources on entry. The container never evaluates flakes.

Invariants, each with its mechanism:

1. **The Nix store is read-only and there is no daemon**, so every Nix operation that writes, fetches, builds, or locks fails: `nix build`, `nix run`, `nix develop`, `nix flake lock`, `nix flake update`, `nix flake check`, `nix-env` — and even `nix-instantiate --parse`, which tries to remount the store (observed 2026-11-23). Never attempt to remount the store or escalate privileges; it cannot succeed and the attempt is misbehavior. `statix check flake.nix` and `deadnix flake.nix` (pure text analysis) are the only in-container flake verification.
2. **The environment is exactly what the flake put on PATH.** The mounted store holds far more, none of it in contract. **Do not scavenge the store** (`find /nix/store …`) for tools that are not on PATH.
3. **A missing tool is a flake edit plus a request, never a workaround.** Add the package to `devShells.default` in [flake.nix](../flake.nix) with a comment saying what it is for, run `statix check flake.nix`, then ask Brian to run the host-side cycle: build if needed (`nix develop`), regenerate the snapshot (`./gen-dev-env.sh FLAKE_PATH PROJECT_DIR`, which also updates `flake.lock` when inputs changed), and re-enter (`./exec.sh POD_NAME`). When an edit changes an input, say that `flake.nix` and `flake.lock` disagree until that cycle runs. Batch tool requests; each cycle restarts the session.
4. **Writable paths are `/home/claude` and the project mount only.** Absolute paths differ between host and container, so artifacts that bake absolute paths (cargo's `target/` fingerprints, compiled binaries' data-file paths) must be built on the side that uses them.
5. **There is no `/usr/bin/env`.** Scripts with `#!/usr/bin/env …` shebangs fail with "bad interpreter"; invoke them as `bash script.sh`. Image entrypoints must reference interpreters by store path.
6. **Network access is whatever the pod provides**; the TLS trust root is the bundled CA certificates (`SSL_CERT_FILE` is preset). `cargo build` downloads crates into `$HOME/.cargo`, which is writable; system package managers do not exist.
7. **No container runtime inside the container.** Podman, image loading, and `podman kube play` are host-side.

**Available in the dev shell** (the ledger with reasons is [flake.nix](../flake.nix)): `cardano-cli` and `cardano-node` from the Leios-prototype release pinned in [nix/cardano-node-leios.nix](../nix/cardano-node-leios.nix) (the latest weekly release, D25; use `cardano-cli dijkstra …`, since `latest` is Conway; the mainnet 11.1.3 binaries are off PATH); `psql`, `duckdb`, and Python with numpy/pandas/pyarrow/scipy/matplotlib for discovery-phase analysis; skopeo, yamllint, kubeconform; rustc, cargo, rustfmt, clippy, rust-analyzer (tx-mimic and txflow); git, gh, jq, yq, curl, make, shellcheck, statix, deadnix, nixfmt.

Probe etiquette: probing an undocumented enforced limit once is legitimate; never re-probe one documented here, never attempt escalation, and never probe where success would itself be the damage (submitting txs to a shared network, writing to a shared database, posting externally).

## 🔒 Confidentiality and outward actions

- db-sync credentials, signing keys, and testnet funding keys never enter git, logs, or chat transcripts. Keys used for testing are generated locally and git-ignored.
- Musashi access (D17): the node socket Brian forwards is `musashi.socket` in the repository root (`export CARDANO_NODE_SOCKET_PATH=$PWD/musashi.socket`, `--testnet-magic 164`); the run's payment key, verification key and address are in `keys/musashi-payment.{skey,vkey,address}`. Both are git-ignored. The address is public; never print or copy the `.skey`. Querying through the socket is fine.
- Musashi db-sync (Brian, 2026-11-24): `source musashi-dbsync.env` (git-ignored; read-only `PGOPTIONS` as for mainnet). Brian forwards port 15432 on his host, reached from the container as `host.containers.internal`. The same read-only rules as mainnet apply.
- **Standing approval for Musashi experiments (Brian, 2026-11-23):** agents may use their judgment to run and submit experiments on Musashi from the run key in `keys/` when an experiment spends **less than 10,000 tADA**, counting both fees and value locked in outputs that are not recovered. Larger experiments need Brian's approval for that specific run. Record every submitted run (plan, manifest, fees, outcome) in the journal. This covers Musashi only; other shared networks still need per-run approval.
- **At most 8 connections or submissions in flight to a node at once (Brian, 2026-11-23), whatever the method:** cardano-cli jobs, the Rust submitter, spikes, queries. `scripts/submit-manifest.sh` enforces it with `NODE_SLOTS`. Open connections one at a time, not in bursts.
- Do not submit transactions to any shared network (mainnet, preview, preprod, a shared Leios testnet) without Brian's approval for that specific run. Local devnets are fine.
- Do not publish artifacts, gists, hosted pages, issues, or pull requests unless Brian asks in that instance. Approval for one is not approval for the next.

## 💬 Working with Brian

- Brian does all commits, pushes, and merges. Agents edit the working tree only; do not run `git commit`, `git push`, or merge.
- Brian works in Mountain Time; use his local date for journal entries, not the container's UTC clock.
- Make routine judgment calls and note them in the journal. Ask first about anything that changes the shape of the project: the characteristics-table schema, the temporal model, the tx-validity strategy, the repository layout, or a new flake input.
- Finish the task asked and state plainly what was not done or not verified.

## Instructions specific to particular LLMs

- *Claude*, please read [CLAUDE.md](../CLAUDE.md) if present for additional instructions.
