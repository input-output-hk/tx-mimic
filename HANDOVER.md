# Handover: tx-mimic, December 2026

The state of tx-mimic as it was handed to the engineering team on 2026-12-09: what it does, what was shown on Musashi, what is not done, and what to do when Musashi is respun.

## Read in this order

1. [QUICKSTART.md](QUICKSTART.md): build it and run the default workload on Musashi, in a container, with Nix, or without.
2. [README.md](README.md): the settings, the run steps, workloads, protocol parameters, quiet windows, eras and the run report.
3. [AGENTS.md](AGENTS.md): the checks before a change, the rules that hold the design together, safety, and the pins.
4. When something needs its reason, [design/design-history.md](design/design-history.md): every decision (cited as D1, D2, … in code and docs) with its rationale and the alternatives considered. [design/journal/](design/journal/) records every run on Musashi, and [design/lessons-learned.md](design/lessons-learned.md) records the traps hit along the way.

## What it does

`run-batch` plans a workload of transactions shaped like mainnet traffic, sampled as whole rows from a table extracted from mainnet with db-sync ([data/poc/](data/poc/README.md)), with bursty arrival times from a fitted timing model. It builds the plan with [txflow](https://github.com/input-output-hk/txflow), checks the plan's fidelity to its inputs, funds it from a wallet, submits it on schedule over node-to-client connections, checks inclusion, sweeps what is left back to the wallet, and writes a summary and report. It gates on a quiet network and on the fees, and runs as two containers in one Podman pod (a Musashi node and a toolbox) or from a checkout.

Workloads: `mainnet` (the default), and `plutus-linear` and `plutus-squared`, the same rows reweighted toward heavy Plutus execution, to load endorser blocks by execution rather than size. Scale is set by `COUNT` and `DURATION`; mainnet's rate is about 0.32 transactions a second.

## What was shown on Musashi

All in [design/journal/2026-12.md](design/journal/2026-12.md) and [2026-11.md](design/journal/2026-11.md):

- **25× mainnet for an hour** (28,400 transactions) in a quiet window: sends on time, all on chain, inclusion p50 about 48 s.
- **Endorser blocks saturated on execution:** `plutus-squared` at 400 transactions a minute fills most certified endorser blocks to their steps limit (600 × 10⁹) at under half their bytes, in five runs on 2026-12-08 and 2026-12-09. Steps, not bytes or memory, is the limit for such a load.
- **Competing load decides the outcome.** Against John's regular byte-heavy load (about 2 hours from every UTC hour divisible by 4 before the respin), our transactions get few places in endorser blocks: sends fall behind, and a Plutus run started during the load (`plutus-sq-load`) had a third of its workload rejected.

## Known limitations and open issues

- **Not yet realized** in generated transactions: script-address outputs, more than one script input per transaction, datums, and witness-script bytes beyond the burner's (txflow does not build them yet). [README.md](README.md) states what is matched exactly, approximately or not at all.
- **Burner fuel is not capped or reclaimable.** Plutus runs fund a fuel output per script transaction at txflow's burner script; it comes back only when that transaction runs. `MAX_FEES_TADA` caps fees, not fuel, and `sweep-run` cannot recover stranded fuel; the summary's `stranded:` line reports it. Reclaiming it would need a txflow command upstream. The 2,209 tADA stranded by `plutus-sq-load` on 2026-12-09 was abandoned, since the network will be respun.
- **Plutus runs during byte-heavy load** crowd out their own setup transactions, so the workload is sent late and much of it is rejected (most likely expired validity intervals; not confirmed from the run's log). Not fixed: setup would need to land before the load, or the validity windows would need to be longer.
- **Sends fall behind at high rates.** At saturation the backlog shows as late sends (median send lag 134–153 s in quiet windows), not as a full mempool.
- **The protocol-parameter snapshot** ([data/musashi-pparams.json](data/musashi-pparams.json)) has no provenance sidecar. A test ties the planner's built-in parameters and the Plutus V3 cost model to it.
- **The timing comparison** (wavelet variance against the timing spec) is reported but not part of the fidelity verdict, because it could fail only by chance (D30).
- **The mempool census** sees only our own node's mempool; once our transactions fill it, others' cannot be seen there. Check the chain for competing load.

## When Musashi is respun

The last respin (2026-12-04) needed the following; expect the same:

1. **Node and network files:** `bash scripts/bump-musashi-node.sh` moves the pinned node to the latest weekly release and refreshes [nix/musashi/](nix/musashi/); read the release notes it prints. A respin means a new chain: remove the node's chain-database volume and let it sync from genesis. Rebuild and reload both images.
2. **Protocol parameters:** refresh [data/musashi-pparams.json](data/musashi-pparams.json) from the new node (QUICKSTART, "When Musashi's protocol parameters change") and run `cargo test`. If the test fails, the planner's built-in values in `PlanConfig::default` or the burner calibration need updating before runs are trustworthy. If execution limits changed, regenerate `data/plutus-*` (`scripts/check-packaging.sh` checks them).
3. **Era:** a respun network may start in Conway and fork to Dijkstra later; `run-batch` follows the era and refuses a Conway run that would cross an epoch boundary (README, Eras).
4. **Wallet:** the old run wallet has been emptied; make a new one (QUICKSTART) and fund it from the faucet. A saturation run of 8,000 `plutus-squared` transactions holds about 54,000 tADA at once; 25× mainnet for an hour (28,400 transactions) about 63,000–67,000 tADA. `DRY_RUN=1` prints the exact need.
5. **Quiet windows:** `QUIET_WINDOWS` describes John's regular load (`4h@02:05-04:00`, set in [deploy/tx-mimic.yaml](deploy/tx-mimic.yaml)). Check the new network's load pattern (on [kleioscan](https://kleioscan.com) or in the mempool) and update or clear it, with `CENSUS_SIZES` beside it (the transaction sizes the census attributes to that load).
