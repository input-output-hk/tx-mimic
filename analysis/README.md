# 🤖 Analysis scripts

Exploratory, discovery-mode code behind the timing-model decision ([design-history.md](../design-history.md) D10). Results and interpretation are in [journal/2026-11.md](../journal/2026-11.md) (2026-11-23). These scripts are not part of the generator or the extraction pipeline; treat their numbers as ❓🤖 **SCRUTINY** (LLM-run, single simulation seed).

## Input

All scripts read a per-block series exported from cardano-db-sync:

```bash
source dbsync.env
bash analysis/extract-blocks.sh            # epochs 596..668 -> analysis/data/blocks_596_668.tsv.gz
```

`analysis/data/` is git-ignored: the 73-epoch export is about 13.7 MB. The exact query is written beside it as a `.sql` file. Mainnet time is computed as Shelley slot time: slot 4,492,800 = Unix 1,596,059,091, with 1-second slots.

## Scripts

Run each with `python3 -I analysis/<script> analysis/data/blocks_596_668.tsv.gz`. Simulating scripts use `numpy.random.default_rng(1)`.

| Script | Question | Journal table |
|---|---|---|
| [timing_explore.py](timing_explore.py) | Is inclusion Poisson? Fano factors from 1 minute to 1 day, Hurst estimate, cycles, block fullness, epoch 660 | "Temporal structure of mainnet transaction inclusion" |
| [timing_detrended.py](timing_detrended.py) | How much burstiness remains after removing the trend and the daily cycle? | same entry, "mostly not fractal" bullet |
| [timing_resolution.py](timing_resolution.py) | How coarse can an empirical rate series be? | "How coarse can the empirical rate series be?" |
| [timing_cascade.py](timing_cascade.py) | Empirical Haar cascade (wavelet multipliers) | same entry, first follow-up |
| [timing_markov.py](timing_markov.py) | First-order Markov chain, "N following M" | same entry, second follow-up |
| [timing_layers.py](timing_layers.py) | Interpretable layered model (adopted, D10) and the σ calibration factor 1.7 | same entry, third follow-up |
| [utxo_plan.py](utxo_plan.py) | Pre-run UTxO planning: up-front funding and chain depth by lag and routing policy (input: `data/poc/tx_shape.tsv.gz`) | "Pre-run UTxO planning experiment" |

Runtimes are about 10–25 s each.

## On-chain shape of a run

[compare_onchain_shape.py](compare_onchain_shape.py) compares a run's transactions, as db-sync recorded them on chain, with the shape table (weighted). It is called by [scripts/onchain-shape.sh](../scripts/onchain-shape.sh), which renders [sql/onchain_shape.sql.in](../sql/onchain_shape.sql.in) from a txflow manifest:

```bash
source musashi-dbsync.env
bash scripts/onchain-shape.sh runs/RUN/manifest.json runs/RUN/onchain-shape.tsv
```

The first comparison (`batch-20261123b`, 2026-11-24) is in [journal/2026-11.md](../journal/2026-11.md). Known differences for txflow runs: about 75 bytes of attribution metadata per transaction, and one script input per Plutus transaction (design-history.md D18, D22).
