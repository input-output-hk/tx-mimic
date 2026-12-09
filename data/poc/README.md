# 🤖 Proof-of-concept workload (mainnet, epochs 596–668)

A small, committed workload for developing and testing the generator. The shape table and the timing spec were extracted from Cardano mainnet with cardano-db-sync (schema 15.47.6) over the last 73 complete epochs as of 2026-11-23, leaving out the burst epoch 660 ([design-history.md](../../design/design-history.md) D1, D9).

| File | Contents | Schema specification | Format |
|---|---|---|---|
| [tx_shape.tsv.gz](tx_shape.tsv.gz) | Transaction shapes: 5,000 transactions sampled deterministically (seed `leios-txgen-poc-1`), schema version 2: the transaction hash and 19 integer columns in native units, one row per transaction, `weight` = 1 | Column definitions in the header of [sql/tx_shape.sql.in](../../sql/tx_shape.sql.in); design in D6–D8, D11, D12 | gzip-compressed [tab-separated values](https://www.iana.org/assignments/media-types/text/tab-separated-values) with a header row |
| [tx_shape.provenance.yaml](tx_shape.provenance.yaml) | Provenance of the shape table: window, seed, row count, checksum, and the exact SQL that produced it | Written by [scripts/extract-tx-shape.sh](../../scripts/extract-tx-shape.sh); design in D3 | [YAML 1.2](https://yaml.org/spec/1.2.2/) |
| [timing.yaml](timing.yaml) | Arrival-timing spec: mean rate, diurnal amplitude and peak, four burst layers, no episodes; provenance and SQL embedded | Model and fields in the header of [sql/timing.sql.in](../../sql/timing.sql.in) and the comments at the top of the file; design in D10 | [YAML 1.2](https://yaml.org/spec/1.2.2/) |

The shape table and the timing spec may be hand-edited to describe a different workload; record any edit in their provenance. To regenerate from db-sync (deterministic for the same epoch window):

```bash
source dbsync.env
bash scripts/extract-tx-shape.sh leios-txgen-poc-1 5000 data/poc
bash scripts/extract-timing.sh data/poc/timing.yaml
```

Running these later moves the window to the then-latest 73 complete epochs. To reproduce these exact files, run the SQL embedded in their provenance.
