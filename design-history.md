# 🤖👱 Design history — leios-txgen

Dated decisions with their rationale and the alternatives considered. Append-only: never rewrite an entry; correct it with a dated `> [!WARNING]` callout and supersede it with a `> [!TIP]` pointing forward. Newest first.

---

## 2026-11-23

### D13 — txgen: a pure planner library and CLI that emits txflow experiment specs

**Decision (Brian, accepting 🤖's proposal).**
- **Names.** Haskell package `leios-txgen`, executable `txgen`, modules `Leios.TxGen.*`.
- **Command.** `txgen plan` turns (shape table, timing spec, transaction count, duration, seed) into a txflow experiment spec (`version: 0`) with explicit `sources`, `txs` and a per-transaction `schedule` (D11). The planner is pure and seeded; it needs no cardano-api, because txflow's materialise step does coin selection, fees and signing. `txgen check` (fidelity) follows.
- **Phasing.** Phase 1: ADA only (input and output counts, lovelace values, size padding, metadata, validity start, inline datums, schedule, up-front funding, clean-up). Phase 2: native assets (setup-minted token pool, `mint`). Phase 3: Plutus (script inputs, reference scripts, datum-only reference inputs).
- **Scripts.** Until txflow builds `validators` (its spec §3 marks them "not built yet"), use txflow's `cost` burner behind `--scripts=cost|validators`. It adds one fuel input per Plutus transaction, so `n_inputs` is off by one there. Implementing `always_succeeds` in txflow ourselves is separate work.
- **Tokens.** Synthetic. Following txflow's rule, `change` absorbs leftover tokens, so some change outputs carry extra asset entries; where token inputs fall short, the planner mints beyond `n_mint_entries`. Both are counted and reported.

### D14 — Every plan ends with a clean-up phase

**Decision (Brian).** After the workload, the plan includes clean-up transactions (label `cleanup`) that spend every output the workload left unspent, so no tADA stays locked in live UTxOs. They run after the last workload transaction plus a settling delay, in levels of batched consolidation, until one output remains at the run wallet. In phase 1 every leftover is a key-locked output. From phase 3 on, clean-up must also spend script-locked outputs (always-succeeds validators, so spendable) and reference-script and datum outputs created in setup.

### D12 — Shape table schema version 2 (20 columns)

**Decision (Brian: "slightly simplify our current schema and data" to conform to txflow; column choices proposed by 🤖).** Drop `n_required_signers`, `n_withdrawals`, and `plutus_versions`; restore `n_outputs_script_address`. All 20 columns map to txflow graph-IR constructs.

**What is lost** (5,000-row sample, ❓🤖 **SCRUTINY**):
- Required signers (33% of transactions, p99 2): about 30 bytes each, still covered by size padding.
- Withdrawals (4% key-based, 14.8% script-based): reward-account lookups. The script withdrawals' execution units remain in `exunits_mem`/`exunits_steps`, which sum redeemers of all purposes, and are carried by script inputs instead.
- Plutus V1/V2 (24.9% use only V1/V2): cost-model differences. The execution budget is kept, run as V3.

**What is gained.** `n_outputs_script_address` maps to `to: script:<v>`. Mainnet's script pool is nearly self-balancing: 0.691 script-address outputs vs 0.665 script inputs per transaction. Routing outputs as mainnet did needs more up-front funding than free routing (13.6% vs 6.7% of inputs for 100,000 transactions over 24 h with a 60 s lag; 184 vs 91 funding transactions; [journal](journal/2026-11.md)). With unlimited tADA on Musashi that cost is negligible.

**Verification.** Re-extraction with the same seed selects the same 5,000 transactions, with unchanged values in every column common to versions 1 and 2.

### D11 — Conform to txflow's graph-IR syntax and semantics, but not its own limits

**Decision (Brian).** The transaction plan follows txflow's graph IR ([specs/data-model.md](https://github.com/input-output-hk/txflow/blob/main/specs/data-model.md), format `version: 0`, last changed 2026-11-05): `sources`, `txs`, `inputs`, `reference_inputs`, `collateral`, `mint`, `outputs` (`to`, `lovelace: <n>|min|change`, `tokens`, `datum`, `pad_bytes`, `reference_script`), `validators`, `validity`, `metadata`, and the schedule's syntax.

**Ignored:** txflow's own limits:
- the one-hour cap on schedule offsets (in the specification, §5);
- the 200,000-send cap (code only: `MAX_SENDS`);
- the 8 KB metadata cap (specification, §2, "txflow's own");
- the 200-output funding split (describes materialise).

**Obeyed:** mainnet protocol limits: `maxTxSize`, `maxTxExecutionUnits`, reference-script size limits, `maxValueSize`, and the cost-model floor of about 160 CPU steps per memory unit (0.5% of sampled Plutus transactions fall below it and must be adjusted).

**Rationale.** We are close to conformant already, and sharing the format keeps the work interoperable with txflow. Its limits exist for txflow's own tooling, not the ledger.

**Submission.** We will likely write a custom Haskell client rather than use txflow's relay bridge, which runs `cardano-cli transaction submit` against a node socket (`docs/bridge.md`). Candidate references: cardano-node `bench/tx-generator` (node-to-node TxSubmission in `GeneratorTx/NodeToNode.hs` and `SubmissionClient.hs`) and cardano-api's local-socket submission.

**Open.**
- Whether txflow's `always_succeeds` validators burn their declared budget. Brian says they do, but no implementation was found under that name in txflow's Rust sources on `main` (2026-11-23); the burner (`crates/txflow/src/burner.rs`) exists.
- Which execution-unit ratios such validators can reach.

### D10 — Timing model: interpretable layered Poisson rate, fitted by SQL, stored as YAML

**Decision (Brian).** Arrivals are Poisson with rate = `mean_rate` × diurnal × layers, where:
- diurnal is a single cosine with an `amplitude` and a `peak_hour_utc`;
- each layer is a log-scale Ornstein–Uhlenbeck multiplier given as a `timescale_s` and a typical ×/÷ `factor` (4 layers: 1 h, 4 h, 2 days, 10 days);
- `episodes` is empty by default. Mainnet's epoch 660 burst is reported only as a commented-out opt-in stress scenario.

The spec is a hand-editable YAML file (`timing_schema_version: 1`). [sql/timing.sql.in](sql/timing.sql.in) computes every parameter, and [scripts/extract-timing.sh](scripts/extract-timing.sh) writes the YAML with the rendered SQL embedded (D3). The first fit is [data/poc/timing.yaml](data/poc/timing.yaml).

**Rationale.** Brian: a user can hand-write a shape table to study a particular workload, and should be able to do the same for timing without deep statistical machinery. The use is load testing on a public testnet, so coarse representativeness suffices. Scaling load is one edit (`mean_rate`), and plain Poisson is a special case.

**Alternatives considered** (all evaluated by simulation on epochs 596–668; [journal](journal/2026-11.md)):
- Per-block series replayed or bootstrapped: exact, but about 1.5 M rows.
- Plain rate series at R = 5, 15, or 60 minutes (105k / 35k / 8.8k rows): reproduces burstiness at scales ≥ R, but is a table of numbers, not something a person can write.
- Empirical Haar cascade (4,096-second base plus split-fraction quantiles, after Riedi et al.'s Multifractal Wavelet Model): good fit with about 8.3k stored numbers, but not interpretable.
- First-order Markov chain on per-bin counts (Brian's suggestion): fine within its step, but forgets within about an hour, so it is 10–40 times too smooth at 1 day.
- Fractal (long-range-dependent) model: after removing the daily cycle and trend, correlation dies within about a day, so the data do not support it.

**Known limitations.**
- The band-pass estimate of each layer's σ is multiplied by a single calibration constant, 1.7, chosen by simulation so that Fano factors match within about 15% from 5 minutes to 1 week (❓🤖 **SCRUTINY**). A wavelet-variance fit would remove the constant.
- One cosine flattens the real diurnal profile: 0.79–1.26, with a sharp rise to a 15–16 h UTC peak and a plateau to 21 h, against the cosine's ±0.18 around 17.5 h.
- No weekly cycle (×1.17 on mainnet).
- Fitted from inclusion times (block granularity), not mempool arrivals.

### D9 — Exclude epoch 660 from the shape table

**Decision (Brian).** Leave epoch 660 out of the transaction-shape table. The window stays epochs 596–668 (D1) minus 660, so the shape table draws on 72 epochs.

**Rationale.** Epoch 660 held 1,780,896 transactions, about ten times its neighbors (110k–260k for epochs 657–663). They were overwhelmingly minimal payments (median 265 bytes, 1 input and 2 outputs, 3.2% Plutus), so the burst would have supplied 14.3% of the sample and pulled the shape mix toward tiny payments ([journal](journal/2026-11.md)). The shape table describes what transactions look like; a burst is a matter of *when* they arrive, so it belongs to the timing model (D5), where it is exactly the intermittency we want.

**Alternatives considered.** Keep it, which reproduces the literal mainnet mix including the burst. Downweight it to a typical epoch's volume, which keeps some of its transactions at the cost of a weighting rule we would have to justify.

**Mechanism.** `scripts/extract-tx-shape.sh` takes an `EXCLUDE_EPOCHS` argument that defaults to `660` and is recorded in the provenance sidecar. The timing model will be extracted separately and is not affected.

### D8 — Proof-of-concept extract: deterministic 5,000-transaction sample

**Decision (Brian).** Before the full extraction, produce a proof-of-concept table of 5,000 transactions sampled uniformly from the 73-epoch window. The sample must be deterministic, and the sample is selected *first* and then joined against; we never run the full query and sample afterwards.

**Mechanism (proposed, 🤖).** Rank every valid transaction in the window by `md5(<seed> || tx hash)` and keep the 5,000 lowest. This gives the same sample for the same seed and window regardless of physical row order or vacuuming. PostgreSQL's alternatives are weaker: `TABLESAMPLE … REPEATABLE (seed)` depends on the table's physical page layout, which changes as db-sync appends and vacuums; `setseed()` + `random()` depends on the order rows are scanned.

### D7 — Model datum-only reference inputs

**Decision (Brian).** Count reference inputs that supply a datum but no script, alongside reference inputs that supply a script.

### D6 — Plutus and reference-script faithfulness: level B (per-transaction aggregates)

**Decision (Brian).** One flat table of per-transaction aggregates. Script-related load is captured as counts, summed bytes, summed execution units, and Plutus-version bitmasks. No per-redeemer or per-script auxiliary table, and no script identities (so no modeling of script reuse).

**Alternatives considered.** (A) size only: misses referenced-script load, which on epoch 668 was 3.0× total transaction bytes ([journal](journal/2026-11.md)). (C) Level B plus a list-valued `ref_script_ids` column and a script-pool table, to capture reuse and cache effects: deferred, and B's columns are designed so C can be added later as one column. (D) Per-redeemer auxiliary table: rejected, because a burner-style validator fits a transaction's total budget anyway, so the per-redeemer split could not be reproduced faithfully.

### D5 — Arrival timing is a separate model

**Decision (Brian).** Arrival timing (temporal intermittency) gets its own table and model, separate from the transaction-shape table.

**Rationale.** Joint modeling is overkill at this stage.

**Accepted cost.** Any correlation between transaction shape and arrival time is lost, for example bursts dominated by one application's script transactions.

### D4 — Failed transactions are out of scope

**Decision (Brian).** Exclude phase-2-failed transactions (`tx.valid_contract = false` in cardano-db-sync) from the workload model.

**Rationale.** They are too rare on mainnet to affect the workload shape.

**Alternative considered.** Keep and label them so the generator could optionally emit collateral-consuming failures. Rejected for now; revisit only if a Leios study specifically needs failure load.

### D3 — Provenance is a YAML sidecar that embeds the query

**Decision (Brian).** Every extracted table has a YAML (YAML Ain't Markup Language) provenance sidecar. It records the db-sync schema version, network, epoch and slot range, extraction time, table schema version, and the **full text of the SQL query** that produced the table.

**Rationale.** Embedding the query, rather than pointing at a file and git revision, makes each table reproducible on its own even if the repository's `sql/` files later change.

**Alternative considered.** A JSON sidecar referencing the query by path and git revision. Rejected: YAML is easier to read, and a path plus revision depends on the repository history staying intact.

### D2 — Tables are gzipped TSV

**Decision (Brian).** Extracted tables are tab-separated values (TSV), gzip-compressed (`*.tsv.gz`).

**Alternatives considered.** Gzipped CSV (comma-separated values), which was proposed first; Parquet, which is compact and typed but poorly supported from Haskell. DuckDB can still convert to Parquet for ad-hoc analysis.

### D1 — Source window is the last 73 full epochs

**Decision (Brian).** Extract from the most recent 73 *complete* mainnet epochs available in db-sync, which is about one year (73 × 5 days = 365 days). On 2026-11-23 the latest complete epoch was 668, so the window would be epochs 596–668. The window moves, so each extraction pins its epoch range in its provenance sidecar.

**Rationale.** A year averages over seasonal and launch-driven shifts in traffic while staying recent.

**Alternative considered.** The last 30 days (about 0.93 million transactions), proposed first. Rejected as too exposed to short-term shifts in which applications are active.

### D0 — Workload representation: long-form weighted rows (direction agreed; details open)

**Decision (Brian, direction only).** Represent the workload as a long-form table of transaction characteristics with an integer weight, rather than a dense multidimensional probability array. A dense array is a special case: a binned, aggregated long-form table.

**Rationale.** A dense array over around ten dimensions is almost entirely empty; it forces bin edges to be chosen before the data is seen; and sampling inside a bin invents values. Long-form rows keep the joint distribution exact and allow optional coarsening later without changing the schema.

**Open.** Brian is concerned about adding auxiliary tables (per-redeemer, per-script). How much faithfulness is required is still under discussion, so the column set is not yet decided.
