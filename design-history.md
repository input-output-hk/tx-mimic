# 🤖👱 Design history — leios-txgen

Dated decisions with their rationale and the alternatives considered. Append-only: never rewrite an entry; correct it with a dated `> [!WARNING]` callout and supersede it with a `> [!TIP]` pointing forward. Newest first.

---

## 2026-11-23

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
