# Quick start

Build tx-mimic and run its default workload on the Musashi Leios testnet: 10,000 mainnet-shaped transactions over one hour, sampled from the proof-of-concept tables in [data/poc/](data/poc/README.md). One command, `run-batch`, plans the batch, funds it, submits it on schedule, checks inclusion, sweeps the leftover tADA back to the wallet, and writes a report. Choose the section that matches how you work. The [README](README.md) covers the settings and the design behind them.

All three ways need:
- **A funded Musashi wallet** in a directory `keys/`, holding `musashi-payment.skey` and `musashi-payment.address`. To make one with `cardano-cli`, then fund the address with tADA (for example from the [Musashi faucet](https://faucet.leios.play.dev.cardano.org/basic-faucet)):
  ```bash
  mkdir -p keys
  cardano-cli address key-gen --verification-key-file keys/musashi-payment.vkey --signing-key-file keys/musashi-payment.skey
  cardano-cli address build --payment-verification-key-file keys/musashi-payment.vkey --testnet-magic 164 --out-file keys/musashi-payment.address
  ```
  Keep the `.skey` private.
- **A Musashi node synced to the tip**, with its socket reachable (the container setup runs its own).
- **A dry run first.** `DRY_RUN=1` plans and checks the batch without submitting anything, and prints how much tADA the wallet needs (`funding wallet needs at most …`) and what the fees will be. The run stops itself if the fees reach `MAX_FEES_TADA` (default 9,000).

Every run writes to `runs/YYYY-MM-DD-NAME/`; `summary.txt` and `report.txt` there are the results.

## Non-Nix users

Linux only. You need `git`, `bash`, `gawk`, `jq`, `python3` (standard library only), `curl`, and a stable Rust toolchain (`cargo`, for example from [rustup](https://rustup.rs)).

1. Clone:
   ```bash
   git clone https://github.com/input-output-hk/tx-mimic.git
   cd tx-mimic
   ```
2. Get the Leios-prototype `cardano-node` and `cardano-cli` at the release this repository pins (the `version` in [nix/cardano-node-leios.nix](nix/cardano-node-leios.nix), `rc-2026w49a` at the time of writing, for the network respun on 2026-12-04), and put them on `PATH`:
   ```bash
   REL=rc-2026w49a
   mkdir -p node && curl -fsSL "https://github.com/input-output-hk/ouroboros-leios/releases/download/$REL/cardano-node-leios-x86_64-linux.tar.gz" | tar -xz -C node
   export PATH="$PWD/node/bin:$PATH"
   cardano-cli --version
   ```
3. Start the node with Musashi's network files from [nix/musashi/](nix/musashi/), in a second terminal (from the repository root, with the same `PATH`), and wait until `cardano-cli query tip --testnet-magic 164` shows `"syncProgress": "100.00"` (the first sync takes a while). It runs from inside `nix/musashi/`, as in the node image, so that file names in the configuration resolve:
   ```bash
   (cd nix/musashi && cardano-node run --config config.json --topology topology.json \
     --database-path ../../node/db --socket-path ../../musashi.socket --port 3001)
   ```
4. Create and fund `keys/` (above), then run. The first run builds `tx-mimic`, and txflow at its pinned release, with `cargo`:
   ```bash
   DRY_RUN=1 bash scripts/run-batch.sh first-dryrun
   bash scripts/run-batch.sh first
   ```

## Nix users

With a flakes-enabled Nix on Linux, the flake pins every tool, including `cardano-node` and `cardano-cli`.

1. Clone and enter the development shell:
   ```bash
   git clone https://github.com/input-output-hk/tx-mimic.git
   cd tx-mimic
   nix develop
   ```
2. Start the node (in a second `nix develop` shell) and wait for it to sync, as in step 3 above:
   ```bash
   (cd nix/musashi && cardano-node run --config config.json --topology topology.json \
     --database-path ../../node/db --socket-path ../../musashi.socket --port 3001)
   ```
3. Create and fund `keys/` (above), then run:
   ```bash
   DRY_RUN=1 bash scripts/run-batch.sh first-dryrun
   bash scripts/run-batch.sh first
   ```

The packaged commands do the same from any directory, which then holds `keys/`, `musashi.socket` and `runs/`: `nix shell .#tx-mimic-scripts`, then `run-batch first`. The other packaged commands (`sweep-run`, `check-inclusion`, `stranded-fuel`) look in the same directory, or in `TX_MIMIC_WORK` if set.

## Container users

Two images run together in one Podman pod: the Musashi node, with its chain database in a named volume, and a toolbox holding `run-batch` and everything it needs. You need Podman, and the two images. The images are built with Nix; if you have no Nix, ask someone who has to build them and give you the archives (`podman save -o tx-mimic.tar localhost/tx-mimic:latest`, likewise `musashi-node`), and load them with `podman load -i FILE.tar` instead of step 1.

1. Build and load the images (in a clone, with Nix):
   ```bash
   $(nix build --print-out-paths .#image-musashi-node) | podman load
   $(nix build --print-out-paths .#image-tx-mimic) | podman load
   ```
2. Store the wallet as a Podman secret, and start the pod with a work directory for the runs:
   ```bash
   bash deploy/create-secret.sh keys
   bash deploy/play.sh ~/tx-mimic-work
   ```
3. Wait for the node to sync:
   ```bash
   podman logs -f tx-mimic-node        # Ctrl-C to stop following
   podman exec tx-mimic-toolbox cardano-cli query tip --testnet-magic 164
   ```
4. Run. The pod refuses to start while the node's mempool is more than 25% full; `QUIET_WINDOWS` (John's regular load on Musashi, `4h@02:05-04:00`) makes it refuse a run that would overlap that load too, and `WAIT_FOR_QUIET=1` makes it wait for the next quiet window instead ([README.md](README.md), Quiet windows):
   ```bash
   podman exec -it -e DRY_RUN=1 tx-mimic-toolbox run-batch first-dryrun
   podman exec -it -e WAIT_FOR_QUIET=1 tx-mimic-toolbox run-batch first
   ```
   The results are in `~/tx-mimic-work/runs/`. Stop the pod with `podman kube down deploy/tx-mimic.yaml`; the node's database survives for the next start.

## When Musashi's protocol parameters change

Runs always use the node's current protocol parameters, so a change never makes a run invalid. But `run-batch` compares them with the snapshot packaged in [data/musashi-pparams.json](data/musashi-pparams.json), and when they differ it says so:
- `protocol parameters differ from the packaged snapshot: …` — the run goes on. Refresh the snapshot (`cardano-cli dijkstra query protocol-parameters --testnet-magic 164 --out-file data/musashi-pparams.json`, or from the pod `podman exec tx-mimic-toolbox cardano-cli dijkstra query protocol-parameters --testnet-magic 164 > data/musashi-pparams.json`), commit it, and rebuild the image.
- `the planner's built-in protocol parameters are out of date …` — the run stops, because a fee, size or execution-unit parameter that tx-mimic's planner has built in changed. Report it to the repository's maintainers; `ALLOW_PPARAMS_DRIFT=1` runs anyway, with the planner's estimates off ([README.md](README.md), Protocol parameters).

## Plutus-heavy runs

`WORKLOAD=plutus-squared` samples the same mainnet transactions, weighted toward heavy Plutus execution, to load endorser blocks by execution rather than by size ([README.md](README.md), Workloads). It usually fails the fidelity check by a small, known margin, so allow that. For example, the 20-minute run that filled most endorser blocks to their steps limit on 2026-12-08 (about 8,800 tADA in fees, and about 52,600 tADA in the wallet while it runs):
```bash
podman exec -it -e WORKLOAD=plutus-squared -e COUNT=8000 -e DURATION=20m -e WAIT_FOR_QUIET=1 -e ALLOW_FIDELITY_FAIL=1 -e MAX_FEES_TADA=9800 tx-mimic-toolbox run-batch plutus-sat
```
A run needs its `DURATION` plus about 35 minutes of quiet window (start delay, setup, clean-up and a margin for inclusion), so 80 minutes is the longest that fits John's 115-minute quiet windows; the gate checks this ([README.md](README.md), Quiet windows). The fuel that `plutus-squared` funds for its script transactions (about 11,600 tADA for this run) comes back as they run; if a run dies partway, the summary's `stranded:` line says how much stayed behind ([README.md](README.md), Burner fuel).
