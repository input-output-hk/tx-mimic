# 🤖👱 Design history — leios-txgen

Dated decisions with their rationale and the alternatives considered. Append-only: never rewrite an entry; correct it with a dated `> [!WARNING]` callout and supersede it with a `> [!TIP]` pointing forward. Newest first.

---

## 2026-11-23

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
