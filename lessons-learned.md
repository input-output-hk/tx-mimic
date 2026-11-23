# 🤖 Lessons learned — leios-txgen

Resolved gotchas, false starts, and fixes. Append-only: correct with a dated note, never a silent rewrite. Newest first.

---

## 2026-11-23

### db-sync queries: aggregate child tables by per-transaction lookup, never by CTE join over the whole table

**Symptom.** A query sampling 5,000 transactions and aggregating their inputs and outputs in CTEs (`WHERE tx_in_id IN (SELECT id FROM sample) GROUP BY …`, then joined) failed with `invalid page in block … of relation …` on a corrupt `tx_out` page that no sampled transaction used. An earlier all-in-one `EXISTS` query also timed out at 5 minutes on one epoch.

**Mechanism.** PostgreSQL's planner does not know the sample is small, so it chose merge joins that walk all of `tx_in` and `tx_out` (tens of GB) in index order. That is slow, and it reads every heap page, including corrupt ones.

**Fix.** Express per-transaction aggregates as `CROSS JOIN LATERAL (SELECT … WHERE child.tx_id = s.id)`, which forces an index lookup per sampled transaction. For tables with no index on the consuming transaction (`redeemer.tx_id` and `reference_tx_in.tx_in_id` on this instance), scan once, filtered to the sample into a `MATERIALIZED` CTE, then do lateral lookups from those rows.

**Validation.** `EXPLAIN (COSTS off)` on the rendered query: every `tx_in` and `tx_out` scan line must be followed by an `Index Cond`, and the only `Seq Scan` lines should be on the tables that lack an index. See [sql/tx_shape.sql.in](sql/tx_shape.sql.in).

### Temporary tables need a read-write transaction; use MATERIALIZED CTEs instead

`CREATE TEMP TABLE` fails under `default_transaction_read_only=on` ("cannot execute CREATE TABLE in a read-only transaction"). `BEGIN READ WRITE` would allow it, but the configured role can write 75 of 79 db-sync tables, so that would drop our only guard. `WITH … AS MATERIALIZED (…)` gives the same "select once, join many times" behavior read-only.

### Deterministic sampling in PostgreSQL: rank by a seeded hash

`TABLESAMPLE … REPEATABLE (seed)` depends on physical page layout, which changes as db-sync appends and vacuums; `setseed()` + `random()` depends on scan order. `ORDER BY md5(seed || encode(tx.hash, 'hex')) LIMIT n` depends only on the seed and the chain. Verified 2026-11-23: two runs of the extraction script gave byte-identical gzipped output (`gzip -n` omits the timestamp).

### GHC 9.12.4 panic building ghcide 2.13.0.0 (nixpkgs 26.05)

GHC panics (`GHC/Core/Subst.hs:196`, implicit-parameter dictionaries `$dIP_*`) while compiling ghcide's profiling objects. Disabling library profiling for ghcide alone then breaks its reverse dependencies ("Perhaps you haven't installed the profiling libraries for package ghcide"). Fix: disable profiling for ghcide, hls-test-utils, and haskell-language-server together. Details and removal criteria are in the WORKAROUND comment in [flake.nix](flake.nix).
