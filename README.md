# tx-mimic

Plans Cardano transaction workloads that mimic mainnet, for load testing Leios testnets such as Musashi. It samples a transaction-shape table and a timing spec, both extracted from mainnet with cardano-db-sync, and writes a [txflow](https://github.com/input-output-hk/txflow) experiment spec. txflow then funds, builds, signs and submits it.

Status: **phase 3** (D22): ADA, native assets (D20), Plutus execution through txflow's burner, reference scripts and datum-only reference inputs. Not yet realized: script-address outputs, more than one script input per transaction, datums, and witness-script bytes beyond the burner's (txflow does not build them yet). The state at handover, known limitations and what to do after a network respin are in [HANDOVER.md](HANDOVER.md). Contributor and agent instructions are in [AGENTS.md](AGENTS.md). How the project got here is in [design/](design/): the decisions and their rationale ([design/design-history.md](design/design-history.md), cited as D1, D2, … throughout), the journal of runs, lessons learned, and the discovery analyses.

To build it and run the default workload on Musashi, without Nix, with Nix, or in containers, see [QUICKSTART.md](QUICKSTART.md).

## Usage

`tx-mimic` is Rust, in [crates/tx-mimic](crates/tx-mimic) (D24). Build and test it inside the Nix dev shell ([flake.nix](flake.nix)):

```bash
cargo build --release -p tx-mimic      # target/release/tx-mimic
cargo test -p tx-mimic
```

The first implementation was Haskell; it was retired on 2026-11-24 after the Rust version wrote byte-identical plans and reports for the same inputs and seed (D24, D25; it is in git history).

Plan 10,000 transactions over one hour from the proof-of-concept inputs in [data/poc/](data/poc/README.md):

```bash
target/release/tx-mimic plan \
  --shape data/poc/tx_shape.tsv.gz --timing data/poc/timing.yaml \
  --count 10000 --duration 1h --seed 42 --start-hour-utc 15 \
  --out run.yaml
```

This writes:
- `run.yaml`: a txflow experiment spec (`version: 0`) with explicit funding `sources`, setup transactions (`u…`, which mint tokens and split funding), reference-script pool transactions (`r…`), workload transactions (`t…`, label `workload`), clean-up transactions (`c…`, label `cleanup`, D14) that consolidate every leftover output, and one schedule release per transaction;
- `run.report.yaml`: the funding the wallet must offer (`funding_required_lovelace`, an upper bound including txflow's funding-fee reserve; also printed on stderr), funding and clean-up overhead, chain depth, when the schedule's last release falls (`schedule_end_ms`: the setup lead, the workload and the clean-up levels), the burner fuel funded for script transactions (`burner_fuel_lovelace`), the arrival-rate scale and burstiness, and the fidelity section (below), which holds the workload's means against the shape table.

Options (`tx-mimic plan --help`):
- `--lag` (default 60s): minimum age of an output before it is reused.
- `--max-depth` (default 50): longest dependency chain.
- `--start-hour-utc`: the hour of day for the diurnal term.
- `--experiment`, `--wallet`, `--target` (default `relay`), `--via` (default `n2n`): txflow names.

Durations are an integer with an optional unit `ms`, `s`, `m`, `h` or `d`, like `3600`, `90m`, `1h` or `500ms`; `--duration` must be positive.

`--no-cleanup` omits the clean-up phase (D14, D21): leftovers and their tokens stay at the run address and no recovery step is needed, for networks that will be respun anyway. `--no-scripts` turns phase 3 off (no burner runs, reference scripts or reference inputs; the plan is then the phase-2 plan). `--no-assets` gives ADA-only (phase-1) transactions; `--no-padding` leaves every transaction at its natural size (for calibrating the size estimate). `--inline-datums` emits inline datums, which txflow's IR does not accept yet (design-history D16); it is off by default.

Validate a plan against txflow offline (`txflow check`, then `materialise` against txflow's public dummy context with Musashi's protocol parameters from [data/musashi-pparams.json](data/musashi-pparams.json), a snapshot (refreshed 2026-12-08), or `PPARAMS=FILE`; nothing is submitted):

```bash
bash scripts/txflow-offline-check.sh run.yaml   # builds txflow first if needed (scripts/txflow.sh)
```

txflow is built at the commit pinned in [nix/txflow.json](nix/txflow.json) (a release, or a commit on txflow's main after one: now `0.4.0-unstable-2026-12-07`, v0.4.0 with the N2C `fund`, `replay` and `mempool` commands we contributed (D27) plus the `refInputsCostPerMultiAssetByte` name from txflow#28): by Nix for the packages and images, and by `bash scripts/txflow.sh` in a checkout, which fetches that commit into `target/txflow/` and builds it with cargo once. Both download GitHub's archive of the commit over HTTPS, so building needs no SSH key or GitHub account. To move the pin, set `version` and `rev` to a release tag, or to a later commit on txflow's main with `version` `<last release>-unstable-<date>`; set `hash` to the commit's archive hash (the hash a failed `nix build` reports, or `nix hash path` of the unpacked archive); and run `bash scripts/check-packaging.sh`, which checks the rev and recomputes the hash.

The same seed and inputs give a byte-identical plan.

Check a plan's fidelity to its inputs (design-history D18). This uses the same inputs as `plan`, adds txflow's built sizes with `--manifest`, and exits with status 1 on fail:

```bash
target/release/tx-mimic check \
  --shape data/poc/tx_shape.tsv.gz --timing data/poc/timing.yaml \
  --count 10000 --duration 1h --seed 42 --start-hour-utc 15 \
  [--manifest run.manifest.json]
```

The report grades each shape column (Kolmogorov–Smirnov distance to the table; exact, approximate, off, limited (realized only as far as txflow allows: `n_script_inputs` is 0 or 1), or not realized in the current phase), the correlations between realized columns, and the arrivals' Haar wavelet variance per time scale against simulations of the timing spec. The timing comparison is reported (`within_band`) but does not decide the verdict, because the plan and the simulations are draws from the same spec and it can only fail by chance (D30). `plan` appends the same section to its report.

### Running a batch on Musashi

One command runs a whole batch. Nothing in it needs db-sync:
0. checks that the network is quiet enough: the whole run fits a quiet window of other known load (`QUIET_WINDOWS`), and the node's mempool is at most `MEMPOOL_MAX_PCT` (25%) full; it refuses otherwise, or waits with `WAIT_FOR_QUIET=1`;
1. builds a chain context from the node;
2. plans, with the start hour set to the schedule's real start;
3. materialises the plan with txflow;
4. gates on the fidelity check and a fee cap, and reports the burner fuel at stake;
5. submits on schedule, retrying children whose parents are not yet spendable;
6. waits until every accepted transaction is on chain;
7. sweeps the run address back to the wallet (burning leftover tokens), and counts any burner fuel left unspent, which the sweep cannot recover;
8. writes `summary.txt` and `report.txt` (below).

```bash
export CARDANO_NODE_SOCKET_PATH=/path/to/musashi.socket   # default ./musashi.socket
bash scripts/run-batch.sh batch10k-a            # runs/YYYY-MM-DD-batch10k-a/
COUNT=300 DURATION=10m ALLOW_FIDELITY_FAIL=1 bash scripts/run-batch.sh smoke
```

It needs `keys/musashi-payment.{skey,address}` (the funding wallet), `cardano-cli`, `jq`, `python3`, `git`, GNU `awk` and GNU `date`, and `cargo` (`yq` and `flock` too with `SUBMITTER=cli`): it builds `tx-mimic` with cargo before each run, and the txflow binary if it is missing. The script header documents its settings: `COUNT` (10000), `DURATION` (1h), `LAG` (300s), `SEED`, `MAX_FEES_TADA` (9000), `DRY_RUN=1` (stop before submitting), `SKIP_SWEEP=1` and `TX_MIMIC`. The steps are also separate scripts: [scripts/musashi-context.sh](scripts/musashi-context.sh), [scripts/submit-manifest.sh](scripts/submit-manifest.sh), [scripts/check-inclusion.sh](scripts/check-inclusion.sh), [scripts/sweep-run.sh](scripts/sweep-run.sh) and [scripts/stranded-fuel.sh](scripts/stranded-fuel.sh).

**Burner fuel.** `txflow fund` sends each script transaction a fuel output at the burner script: its minimum ADA plus the execution fee it pays, about 1.45 tADA a transaction with `plutus-squared`. The fuel comes back when the transaction runs, but for any script transaction that is never sent, never included or rejected it stays at the burner script, where the sweep cannot reach it. `run-batch` prints the fuel beside the fees before submitting, and after the sweep writes `stranded:` to the summary from [scripts/stranded-fuel.sh](scripts/stranded-fuel.sh). Count stranded fuel as spent. A run that dies partway can strand most of its fuel, so a large Plutus run's worst case is its fees plus its fuel (8,000 `plutus-squared` transactions: about 8,800 plus 11,600 tADA).

**Submitter.** By default (`SUBMITTER=txflow`, since 2026-11-24) txflow's own `fund` and `replay` submit over N2C ([design/design-history.md](design/design-history.md) D23; upstream since txflow v0.4.0, D27). `SUBMITTER=cli` sends each transaction through `cardano-cli` instead ([scripts/submit-manifest.sh](scripts/submit-manifest.sh), at most 8 calls at once: `NODE_SLOTS`). The txflow submitter keeps 4 long-lived connections plus one observer (`REPLAY_CONNECTIONS`), refuses to start while the node's mempool is over 90% full, and writes `log/events.jsonl` and `log/results.json`, plus `log/submissions.tsv` in the same format as the `cardano-cli` path. `txflow mempool` logs the node's mempool size, and optionally a census of whose transactions are in it, over one connection: for example `$(bash scripts/txflow.sh) mempool --socket musashi.socket --magic 164 --size 1300` for one sample before a run.

**Workloads.** `WORKLOAD` picks the packaged shape table and timing spec ([design/design-history.md](design/design-history.md) D29): `mainnet` (the default, [data/poc/](data/poc/README.md)), or `plutus-linear` and `plutus-squared` ([data/plutus-linear/](data/plutus-linear/README.md), [data/plutus-squared/](data/plutus-squared/README.md)), the same mainnet rows reweighted toward heavy Plutus execution. Against an endorser block's limits on Musashi (2,000,000 bytes of transactions, 600 × 10⁹ steps, 2.16 × 10⁹ memory; 2026-12-08), the mainnet mix fills the bytes at 43% of the steps budget; `plutus-linear` reaches the steps limit at 80% of the bytes, and `plutus-squared` at 45%, so execution, not size, limits an endorser block of them. Plutus-heavy transactions cost more in fees (about 0.75 tADA each with `plutus-linear` and 1.1 tADA with `plutus-squared`, setup included, against 0.32) and lock more in funding (about 4.6 and 5.8 tADA per transaction), so size `COUNT` and `MAX_FEES_TADA` accordingly: `podman exec -it -e WORKLOAD=plutus-squared -e COUNT=8000 -e ALLOW_FIDELITY_FAIL=1 tx-mimic-toolbox run-batch plutus-a`. `plutus-squared` usually fails the fidelity check by a small margin, because the burner script cannot run below about 239 steps per memory unit, hence `ALLOW_FIDELITY_FAIL=1` (D29). `SHAPE` and `TIMING` override the workload's files.

**Saturating endorser blocks.** On 2026-12-08, 8,000 `plutus-squared` transactions in 20 minutes (`COUNT=8000 DURATION=20m`, about 8,800 tADA in fees) filled most of Musashi's certified endorser blocks to their steps limit, at about 240 transactions and under half their bytes each; at a third of that rate they reached 36% of the steps. Three such runs are compared in [design/journal/2026-12.md](design/journal/2026-12.md) (`plutus-sq-3x-c`). At saturation the backlog shows up as late sends, not as a full mempool.

**Protocol parameters.** Every run queries the node's protocol parameters and builds its transactions with them, so a parameter change on Musashi needs no action to stay valid. Two things do not follow automatically: the planner's built-in values (fees, transaction size, per-transaction execution limits and prices, reference-script pricing, the Plutus V3 cost model behind the burner calibration; `PlanConfig::default` and `MUSASHI_BURNER` in [crates/tx-mimic/src/plan.rs](crates/tx-mimic/src/plan.rs)), and the snapshot in [data/musashi-pparams.json](data/musashi-pparams.json) used by the offline checks and the Plutus-weighted workloads. `run-batch` compares the node's parameters with the snapshot after the context step: a difference in one the planner relies on stops the run (`ALLOW_PPARAMS_DRIFT=1` overrides; the planner's values then need updating), and any other difference is printed with the command to refresh the snapshot. If you see that message, refresh it and commit it, or tell whoever maintains the repository:

```bash
cardano-cli dijkstra query protocol-parameters --testnet-magic 164 --out-file data/musashi-pparams.json
podman exec tx-mimic-toolbox cardano-cli dijkstra query protocol-parameters --testnet-magic 164 > data/musashi-pparams.json   # from the pod
```

If the per-transaction execution limits change, regenerate `data/plutus-*/` too (`bash scripts/check-packaging.sh` notices).

**Quiet windows.** Other load on the network delays a run's sends: on 2026-12-02 a 25× run overlapped John's load, the mempool filled, and 37% of sends went out more than 10 s late ([design/journal/2026-12.md](design/journal/2026-12.md)). `QUIET_WINDOWS` describes such load as a repeating cycle in UTC, `PERIOD@START-END` for the quiet part ([scripts/quiet_window.py](scripts/quiet_window.py)); John's on Musashi is `4h@02:05-04:00`, before the 2026-12-04 respin and again after it (seen 2026-12-05), and the pod sets that window. The whole run must fit inside one window: the 5-minute start delay, the schedule to its last release (the setup lead of one lag, `DURATION`, and about three more lags of clean-up; the gate makes a trial plan to measure it), and a 10-minute margin (`QUIET_MARGIN`) for the last transactions to be included. With the default 5-minute lag that is `DURATION` plus about 35 minutes, so 80 minutes is the longest run that fits John's 115-minute windows, and a 20-minute run needs 55 minutes. `WAIT_FOR_QUIET=1` sleeps until a window holds the run. On 2026-12-08 John's load ran about 2 h 07 min from 00:00, 04:00, … UTC, so the mempool gate may hold a run for the first few minutes of a window.

**Eras.** A run follows the node's era, Conway or Dijkstra: the context step writes it into txflow's chain context, and txflow encodes the transactions for it. The respun Musashi (2026-12-04) starts in Conway and hard-forks to Dijkstra at an epoch boundary (6-hour epochs), and a Conway transaction is not valid after that. So in Conway `run-batch` refuses a run that would end after the current epoch (`ALLOW_EPOCH_CROSSING=1` overrides that when no hard fork is due). Before the hard fork the network has no endorser blocks, so it carries about mainnet's rate, not a multiple of it.

**The run report** (`report.txt`, `report-windows.tsv`; [scripts/run_report.py](scripts/run_report.py)) comes from the run's own logs: send lag and the share of late sends (`LATE_MS`, 10 s), inclusion latency from the on-chain slots txflow logged (it matched db-sync's within a second on 2026-11-24's run), and the mempool's fill, overall and by 5-minute window. During the replay a census (`CENSUS=1`, every 30 s, one more node connection) samples whose transactions are in the mempool: ours, a size class such as John's 1,300-byte transactions (`CENSUS_SIZES`), and others. `bash scripts/run-report.sh runs/RUN` reruns it.

**Optional, with db-sync.** What the report cannot see is block-level: block sizes and gaps, and whether a transaction came in a ranking block or through an endorser-block certificate. With a db-sync instance, `source musashi-dbsync.env` (read-only) and `bash scripts/onchain-shape.sh runs/RUN/manifest.json runs/RUN/onchain-shape.tsv` compare the transactions as included on chain with the shape table ([sql/onchain_shape.sql.in](sql/onchain_shape.sql.in)).

`bash scripts/onchain-timing.sh runs/RUN` does the same for timing: it follows each workload transaction from its scheduled time to its submission and its block, and summarizes the gaps between blocks ([sql/onchain_inclusion.sql.in](sql/onchain_inclusion.sql.in), [sql/onchain_blocks.sql.in](sql/onchain_blocks.sql.in)).

Outside the agent container, run it inside `nix develop`. Cargo's build directory records absolute paths, so switching between the host and the container rebuilds `tx-mimic` (a few seconds); `CARGO_TARGET_DIR=target-host` keeps the two apart.

### Images and the pod (D25)

Two images, built with Nix on the host ([nix/images.nix](nix/images.nix)):
- `tx-mimic`: `tx-mimic`, txflow, `cardano-cli`, `run-batch` and its steps, and the proof-of-concept data;
- `musashi-node`: the Leios-prototype `cardano-node` at the pinned weekly release, with Musashi's network files ([nix/musashi/](nix/musashi/)).

[deploy/tx-mimic.yaml](deploy/tx-mimic.yaml) runs both in one pod. They share the node's socket, so no ssh forward is needed. The node's chain database and ledger snapshots live in the named volume `musashi-node-state`, which survives rebuilds and `podman kube down`.

```bash
$(nix build --print-out-paths .#image-musashi-node) | podman load
$(nix build --print-out-paths .#image-tx-mimic) | podman load
bash deploy/create-secret.sh keys                      # the funding wallet as a Podman secret
bash deploy/play.sh ~/tx-mimic-work                 # /work: run output and custom tables
podman logs -f tx-mimic-node                        # wait for the node to sync
podman exec tx-mimic-toolbox cardano-cli query tip --testnet-magic 164
podman exec -it -e COUNT=28400 -e MAX_FEES_TADA=9500 -e WAIT_FOR_QUIET=1 tx-mimic-toolbox run-batch x25
```

In the image, `run-batch`, `run-report`, `sweep-run`, `check-inclusion`, `stranded-fuel` and the optional db-sync comparisons `onchain-timing` and `onchain-shape` are commands; settings are the environment variables documented in [scripts/run-batch.sh](scripts/run-batch.sh), set in the kube file or per run with `podman exec -e`. A custom shape table or timing spec goes in the work directory (`-e SHAPE=/work/table.tsv.gz`).

The node follows the latest weekly Musashi release: `bash scripts/bump-musashi-node.sh` moves the pin and refreshes the network files, then rebuild the images. `bash scripts/check-packaging.sh` runs the checks that need no Nix build; `nix flake check` on the host runs the same lint (without kubeconform and the txflow pin checks) and builds everything, tx-mimic's tests included.

## Inputs

- **Shape table** (`*.tsv` or `*.tsv.gz`): one row per transaction shape, with columns defined in [sql/tx_shape.sql.in](sql/tx_shape.sql.in). Rows are sampled whole, in proportion to `weight`. A hand-written table needs only `size_bytes`, `n_inputs` and `n_outputs`; other columns default to 0 and `weight` to 1.
- **Timing spec** (YAML): mean rate, diurnal amplitude and peak, burst layers and optional episodes (D10). See [data/poc/timing.yaml](data/poc/timing.yaml). The planner draws exactly `--count` arrivals over `--duration` from one simulated rate path. `mean_rate` is only used to report the scale factor.

To regenerate both from db-sync, see [data/poc/README.md](data/poc/README.md). `python3 -I scripts/reweight_shape.py MODE SOURCE_DIR PPARAMS OUT_DIR` writes a Plutus-weighted copy of a table (D29); `bash scripts/check-packaging.sh` checks that `data/plutus-*/` are what it makes of `data/poc/`.
