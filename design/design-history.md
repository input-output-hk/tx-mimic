# 🤖👱 Design history — tx-mimic

Dated decisions with their rationale and the alternatives considered. Append-only: never rewrite an entry; correct it with a dated `> [!WARNING]` callout and supersede it with a `> [!TIP]` pointing forward. Newest first.

---

## 2026-12-09

### D31 — Design and agent records move to `design/` for the handover

**Decision (Brian, 2026-12-09; carried out by 🤖).** For the handover to the engineering team, the records of how the project was designed and run move into `design/`: this file, [lessons-learned.md](lessons-learned.md), [journal/](journal/), [analysis/](analysis/) (the discovery scripts), [spikes/](spikes/), and the design-phase [AGENTS.md](AGENTS.md). The two on-chain comparisons that the packaged `onchain-timing` and `onchain-shape` commands run (`compare_onchain_*.py`) move to `scripts/`, since they are product. A short [AGENTS.md](../AGENTS.md) at the root keeps what anyone changing the code needs (checks, statistical ground rules, safety, pins); the agent tools that read it look only at the root.

**Rationale.** The rest of the repository (code, scripts, queries, data, packaging, user docs) is what the team runs and maintains; the design records explain it but are not needed to use it. Separating them makes the product's tree read as a product, while every decision stays one link away.

**Alternatives considered.** Leaving the layout as it was (no churn, but process documents mixed with the product at the root); dropping the records from the repository (loses the rationale the code cites as D-numbers); stripping the D-number citations from the code (loses the reasons behind non-obvious choices).

**Consequences.** Links and path mentions in code comments, scripts, Nix files and docs point at the new places; relative links inside the moved documents were rewritten to stay valid, without changing their text otherwise. Left as they were: `data/`'s tables, timing specs and provenance (which record what generated them; only its READMEs' links changed) and the strings tx-mimic and the scripts write into their outputs (plan and report headers, provenance), so plans and the Plutus-weighted tables are byte-identical. `git log --follow` shows a moved file's history.

### D30 — The timing comparison is reported, not part of the fidelity verdict

**Decision (🤖, at Brian's request to fix the 2026-12-09 review's findings).** `tx-mimic check` and the plan report still compute the Haar wavelet-variance comparison of D18 and print it (`within_band`, the scales outside the band), but the verdict, and so `check`'s exit status and `run-batch`'s fidelity gate, no longer depend on it. The verdict is the shape columns, the correlations and (with a manifest) the built sizes.

**Rationale.** The planned arrivals and the 39 reference paths are drawn by the same function (`arrival_times`) from the same timing spec, so the plan is just one more draw from the reference distribution. Each scale then falls outside the band of 39 with probability 2/40, and with 1 of 8 scales allowed outside, about 6% of correct plans fail: the 2026-12-09 review measured 12 of 200 seeds (`data/poc`, 10,000 transactions, 1 hour), all on timing alone. A test that fails only by chance and can never detect a real fault (a spec unlike mainnet, or sends that drift from the schedule) has no power, and its false failures pushed operators to `ALLOW_FIDELITY_FAIL=1`, which also switches off the shape gates that do have power.

**Alternatives considered.**
- A separate override for timing only (`ALLOW_TIMING_FAIL`): keeps a gate that still cannot detect anything.
- Widen the band (more paths, or more scales allowed outside): lowers the false-failure rate but leaves the test without power.
- Compare against something independent: the timing spec's fit to mainnet arrivals (D10, the journal), or the realized send times against the schedule (the run report's lag already does the second). Worth doing as a separate check if timing fidelity needs a gate; not done here.

**Plans unchanged.** The same inputs and seed give byte-identical plans; only the fidelity section of reports changes (`within_band` instead of a timing `verdict`), and verdicts that failed on timing alone now pass.

---

## 2026-12-08

### D29 — Workload variants by reweighting real rows: `plutus-linear` and `plutus-squared`

**Decision (Brian, 2026-12-08: "Do step 1 with both weightings", after 🤖's proposal).** Besides the mainnet mix, package two Plutus-heavy workloads made from the same proof-of-concept table by changing only the `weight` column, which the sampler already honors (D12) and the fidelity check already uses. `run-batch` picks one with `WORKLOAD=mainnet|plutus-linear|plutus-squared` (default `mainnet`).

- **Transform** ([scripts/reweight_shape.py](../scripts/reweight_shape.py)): `share = max(steps / max tx steps, memory / max tx memory)` from `maxTxExecutionUnits`, then `weight = round(share × 10⁹)` (`plutus-linear`) or `round(share² × 10¹²)` (`plutus-squared`); rows without Plutus get 0. Integer weights, because the schema's `weight` is an integer. The output is reproducible byte for byte, and `check-packaging.sh` regenerates and compares it.
> [!WARNING]
> 2026-12-08 (🤖): the endorser-block limits below came from a stale snapshot. On Musashi they are 2,000,000 bytes of transactions, 600 × 10⁹ steps and 2.16 × 10⁹ memory (refreshed `data/musashi-pparams.json`). With those, the mainnet mix fills the bytes at 43% of the steps budget, and the steps limit binds first for `plutus-linear` (at 80% of the bytes) and `plutus-squared` (at 45%). The conclusion stands, more strongly: the Plutus-weighted workloads make execution, not size, the binding limit. The transform and the tables are unchanged (they use only the per-transaction limits, which did not change).

- **Why:** Leios has its own execution budget per endorser block (200 × 10⁹ steps, 720 × 10⁶ memory, beside 260,000 bytes of transactions). With the mainnet mix an endorser block runs out of bytes at about 17% of its steps budget, so execution limits are never exercised. With `plutus-linear` the steps budget is about 49% used when the bytes are full, and with `plutus-squared` about 88% (memory 70%): bytes and execution bind together.
- **What fidelity means here:** the check compares a run with the weighted table, so a pass means the run matches the declared workload, not mainnet. The provenance sidecar records the transform and the source table's checksum.
- **Limits:** the proof-of-concept table has only 135 transactions above 10⁹ steps, so `plutus-squared` effectively draws from about 107 distinct shapes (`plutus-linear` 787). txflow runs one burner per transaction (D22), so a heavy mainnet transaction's several script runs (4.96 on average under `plutus-squared`) become one run with their combined budget; execution load is matched, script count is not.

**Alternatives considered.**
- *Scaling the execution units of rows* (for example doubling every row's steps): reaches any target, but the rows would no longer be mainnet transactions. That is invented data (AGENTS.md), so not done.
- *Keeping only script transactions* (weight 1 for Plutus rows): 29% of the steps budget at full bytes, too little to exercise execution limits.
- *A larger extract that oversamples script transactions*, weighted by inverse inclusion probability, so that default weights still mean mainnet and the heavy variants draw from thousands of distinct heavy transactions. Better, but it changes how the shape table is sampled; left for Brian to decide.

## 2026-12-04

### D28 — Renamed leios-txgen to tx-mimic, binary and crate included

**Decision (Brian, 2026-12-04: "let's do the rename to `tx-mimic`"; asked about scope, he chose "Everything incl. binary").** Status: done in the working tree; the GitHub repository rename (`input-output-hk/txgen` → `input-output-hk/tx-mimic`) and the image rebuild are host-side steps for Brian.

**Name map.**

| Was | Now |
| --- | --- |
| project, toolbox image, pod, Nix scripts package (`leios-txgen`, `leios-txgen-scripts`, `image-leios-txgen`) | `tx-mimic`, `tx-mimic-scripts`, `image-tx-mimic` |
| crate, executable, Nix package (`txgen`; `crates/txgen`, `nix/txgen.nix`) | `tx-mimic`; `crates/tx-mimic`, `nix/tx-mimic.nix` |
| kube file `deploy/leios-txgen.yaml`; containers `leios-txgen-node`, `leios-txgen-txgen` | `deploy/tx-mimic.yaml`; `tx-mimic-node`, `tx-mimic-toolbox` |
| environment `LEIOS_TXGEN_WORK`, `TXGEN` | `TX_MIMIC_WORK`, `TX_MIMIC` |
| txflow experiment `leios-txgen-NAME`, plan default `--experiment leios-txgen` | `tx-mimic-NAME`, `tx-mimic` |
| OCI labels `io.leios-txgen.*`; `PGAPPNAME` | `io.tx-mimic.*`; `tx-mimic` |
| txflow contribution author `leios-txgen <leios-txgen@users.noreply.github.com>` | `tx-mimic <tx-mimic@users.noreply.github.com>` |

The toolbox container is called `toolbox` rather than `tx-mimic`, so its Podman name is `tx-mimic-toolbox` instead of `tx-mimic-tx-mimic`. `musashi-node` (image) and `musashi-node-state` (volume) keep their names; they never carried the project's name.

**Not renamed, on purpose.**
- Data values: the proof-of-concept table's sampling seed `leios-txgen-poc-1` (it is an input to the `md5` ordering that chose the rows; changing it would select a different sample) and the `dbsync_label` and embedded query text in `data/poc/` provenance, which record the extraction as it ran.
- Append-only records: earlier journal, design-history and lessons-learned entries keep the old names; this entry is the map between them.
- The agent's container (`leios-txgen-env`, from claude-env) and its checkout directory are Brian's host setup, not this repository.

**Effect on plans.** None for the same inputs and seed apart from names: a 500-transaction plan from the old and new binaries differs only in its two header comment lines (`Generated by …`, `Command: …`); the default experiment name changes only if `--experiment` is not given.

**Alternatives considered.**
- **Rename only the GitHub repository and prose, keep `leios-txgen` for images, pod and packages:** least churn, but the repository and what it builds would carry different names indefinitely.
- **Rename the project names but keep the binary `txgen`:** keeps the command short and the README examples familiar, but `txgen` is also the generic name of cardano-node's `bench/tx-generator` family, and a split name invites confusion.
txflow from its upstream release; the submodule and patches retired

**Decision (Brian, 2026-12-04: "Will merged the PRs, so please switch to using those. I presume that we can eliminate that submodule.").** Status: implemented; the Nix build of the new pin runs on the host.

**What happened upstream.** Our three patches went up as stacked pull requests on 2026-12-03 (journal). Will Wolff merged #21 (offset cap) as is. He landed #22 and #23 together as #25: our two commits rebased, plus his fixes for his review (a duplicate send's rejection no longer overwrites an earlier acceptance; a `--give-up-after` limit, default 10 min, when the node cannot be reached; a cap on the census's set of distinct ids), and released them as **txflow v0.4.0** (`fe81123`, 2026-12-04). Between our old base `5c0b0c2` and v0.4.0, `txflow-core`, `materialise.rs` and the burner changed only by our own patches, so plans, manifests and the size calibration (journal 2026-11-23) are unaffected; the command-line flags we use are unchanged.

**What changed here.**
- The pin is [nix/txflow.json](../nix/txflow.json) (`version`, `rev`), read by Nix and by the scripts.
- Nix ([nix/txflow.nix](../nix/txflow.nix)) fetches that commit and builds it with txflow's own `Cargo.lock`, with no patches.
- In a checkout, [scripts/txflow.sh](../scripts/txflow.sh) fetches the commit into `target/txflow/REV` (git-ignored) and builds it with `cargo build --locked`; `run-batch.sh`, `sweep-run.sh` and `txflow-offline-check.sh` use it. The packaged commands still get the Nix-built txflow through `TXFLOW`.
- Removed: the `vendor/txflow` submodule and `.gitmodules`, `patches/txflow/`, `scripts/apply-txflow-patches.sh`, and the patched lock-file copy `nix/txflow/Cargo.lock`. `scripts/check-packaging.sh` now checks that the pinned rev is the commit of the tag `v<version>`.
- Future txflow changes go upstream as pull requests (AGENTS.md).

**Alternatives considered.**
- **Keep the submodule at v0.4.0, without patches:** keeps txflow's sources in the tree, but every clone then needs `--recurse-submodules`, and a flake still cannot see submodule contents, so Nix would keep its own pin anyway. `scripts/txflow.sh --src` gives the sources when needed (the offline check uses its examples).
- **`cargo install --git … --rev`:** simpler, but the source lands in cargo's cache under a path that is not stable, and the offline check needs `examples/`.
- **txflow's release binaries (v0.4.0 ships `x86_64-unknown-linux-gnu` and `aarch64-apple-darwin` tarballs):** no Rust build at all, but built for the `-linux-gnu` target (glibc), which on Nix means patching the binary, and there is none for aarch64 Linux; building from the pinned source works everywhere cargo does.

## 2026-12-02

### D26 — Runs gate on a quiet network and report from their own logs; db-sync is optional

**Decision (Brian, 2026-12-02: "proceed with item 1 and the rest of the packaging. Organize the workflow so that it does not depend upon dbsync"; 🤖 design).** Status: implemented; the gate and the report are tested offline, the census and the gate's mempool sample need a live node.

**Why.** The 25× run of 2026-12-02 (`x25-pod`) overlapped John's load: the node's mempool filled from 16:02Z, 37% of workload sends went out more than 10 s late, and inclusion took a median 132 s after the first send instead of 46 s. The run summary's p50 lag (1 ms) and p99 hid that. Musashi's db-sync, which the on-chain comparisons used, is down until after the respin, and may not come back for every network the pod targets.

**What changed.**
- **Quiet-network gate** (`scripts/run-batch.sh` step 0, before anything is planned, so a refusal costs nothing):
  - `QUIET_WINDOWS`: known other load as repeating UTC cycles, `PERIOD@START-END` for the quiet part ([scripts/quiet_window.py](../scripts/quiet_window.py)). The whole run must fit in one window: start delay + `DURATION` + `LAG` + `QUIET_MARGIN` (10 min). The pod sets John's cycle, `4h@02:05-04:00`; the script's default is empty (no check).
  - `MEMPOOL_MAX_PCT` (25): one `txflow mempool` sample. Before `x25-pod` the mempool never passed 14%; John's load filled it. 100 turns the check off.
  - Refuses by default, naming the next start that fits; `WAIT_FOR_QUIET=1` sleeps and rechecks instead (D25's "later, optional" `WAIT_FOR_QUIET`). A dry run only reports what the gate would do.
- **Census during the replay** (`CENSUS=1`, every `CENSUS_EVERY` = 30 s): `txflow mempool --manifest` counts our transactions, a size class (`CENSUS_SIZES`; the pod sets 1300, John's) and others, into `log/mempool.tsv`. It takes one node connection, so with it `REPLAY_CONNECTIONS` may be at most 7 (8 in all, the AGENTS.md limit). It answers the question `x25-pod` left open: whose transactions fill the mempool.
- **Run report without db-sync** ([scripts/run_report.py](../scripts/run_report.py), at the end of every run and as `run-report RUN_DIR`): send lag and the late share (`LATE_MS`, 10 s), inclusion latency from the on-chain slots txflow's replay logs (slot time = Shelley `systemStart` + slot, 1-s slots on Musashi, packaged with the scripts), and the mempool's fill and census, overall and by 5-minute window. Three of its lines go into `summary.txt`.
  - Checked against db-sync on `x25-1h` (2026-11-24): inclusion after first send p50 45.6 s and p99 126.5 s from slots, against 45.5 s and 125.9 s from db-sync block times.
- **db-sync becomes optional:** `onchain-timing` and `onchain-shape` stay (scripts and image commands) for what only block data shows: block sizes and gaps, and ranking block against endorser-block certificate. Nothing in `run-batch` used db-sync before either; the change is that the report now covers timing without it.
- **Packaging:** `nix flake check` (lint as a derivation, [nix/checks.nix](../nix/checks.nix), plus txgen with its tests, txflow, the scripts package and both images); the scripts package carries Musashi's Shelley genesis and a `run-report` command; the Haskell entries left `.gitignore`.

**Alternatives considered.**
- **Gate on the mempool alone:** it sees load already present, not load about to start; `x25-pod` started in an empty mempool 38 minutes before John's load.
- **Hard-code John's cycle:** it is someone else's schedule and may change with the respin, so it is a setting the pod fills in.
- **Throttle or pause the replay when the mempool fills:** changes the workload's timing, which is what the run measures; better to not start.
- **Inclusion from `check-inclusion.sh`:** it knows whether, not when; txflow's logged slots give when.
- **Block data over chain-sync (no db-sync):** would recover block sizes and the endorser-block split, but means new txflow code; not needed yet.

## 2026-11-24

### D25 — Packaging: two Nix-built images in one Podman pod; the node tracks the latest Musashi release; node state in an external volume

**Decision (Brian, 2026-11-24, accepting 🤖's outline with two changes: no node logging modifications, and the latest weekly release).** Status: **proposed, not built.** It fills in the AGENTS.md deliverables (an Open Container Initiative (OCI) image built by Nix, and a Podman kube file).

**Image technique.**
- **Builder:** images are built as in [functionally/claude-env](https://github.com/functionally/claude-env): a `buildEnv` of the contents, a hand-written `/etc/passwd` and `/etc/group`, and a container that waits (`sleep infinity`) for `podman exec`.
- **Two changes from claude-env:**
  - `dockerTools.streamLayeredImage` instead of `buildLayeredImage`, so no image tarball is left in the Nix store. Load it with `$(nix build --print-out-paths .#image-txgen) | podman load`.
  - Self-contained images. claude-env's PATH relies on the host's `/nix/store`, mounted into the container; ours must run on a machine without Nix, so nothing comes from host mounts.
- **Both images:** `cacert` with `SSL_CERT_FILE` set, and OCI labels: source revision, txgen version, txflow revision and node release tag.
- **Building:** host-side, since the agent container cannot build (AGENTS.md, container limits).

**Image 1: `leios-txgen` (flake outputs).**
- **`txgen`:** `rustPlatform.buildRustPackage` from `crates/txgen` and `Cargo.lock` (D24).
- **`txflow`:** `buildRustPackage` from the `vendor/txflow` submodule, with `patches = [ ./patches/txflow/*.patch ]`. Nix applies our patches at build time, so the image never depends on the working-tree copy of the submodule.
- **`cardano-cli`:** from `nix/cardano-node-leios.nix`, at the same release as the node image.
- **`leios-txgen-scripts`:** `scripts/run-batch.sh` and the scripts it calls, plus the on-chain checks, wrapped with `writeShellApplication`. That pins their dependencies on PATH and runs shellcheck at build time. The dependencies:
  - `jq`, `gawk`, `gnused` and `coreutils`;
  - `util-linux` (`flock`);
  - `python3` (`check-inclusion.sh` and the comparisons);
  - `postgresql` (`psql`, for the on-chain checks).
- **`leios-txgen-data`:** `data/poc/` (shape table, timing spec, provenance) and `data/musashi-pparams.json`, under `share/leios-txgen/data`.
- **Script change needed first: a packaged mode.** The scripts assume a repository checkout. Packaged mode works like this:
  - `SHAPE`, `TIMING`, `TXGEN` and `TXFLOW` default to the packaged data and binaries;
  - new `RUNS_DIR` and `KEYS_DIR` settings default under `/work`;
  - the `git check-ignore` guard, the `cargo` build and `apply-txflow-patches.sh` apply only inside a checkout.

  Repository behavior does not change.

**Image 2: `musashi-node`.**
- **Binaries:** the prebuilt, musl-static `cardano-node` from the **latest official Musashi release tag** of input-output-hk/ouroboros-leios (`rc-2026wNN`, weekly; `rc-2026w47` on 2026-11-24). No node or tracing modifications (Brian).
- **Network files:** Musashi's `config.json`, `topology.json`, the five genesis files (Byron, Shelley, Alonzo, Conway, Dijkstra) and `peer-snapshot.json`, from the Operations Book (`book.play.dev.cardano.org/environments-pre/leios/`). Each is fetched with a pinned hash and installed under `/config`. A mounted `/config` overrides them.
- **Latest, yet reproducible:** a Nix build cannot ask GitHub for "latest" without becoming impure. So the tag stays pinned by hash in `nix/cardano-node-leios.nix`, and a new `scripts/bump-musashi-node.sh` moves the pin each week. It:
  - finds the newest `rc-2026wNN` release;
  - checks it against the network's `MinNodeVersion`;
  - computes the tarball hashes and the `leios-prototype` revision (the recipe already in that file's header);
  - refreshes the network files' hashes;
  - prints a summary for the bump commit.

  The same pin feeds the dev shell's `cardano-cli`, so the shell, the txgen image and the node image always run one release.
- **This replaces D17's rule** of following the Operations Book's recommended week rather than the newest. It is safe while a new release keeps "no resync, no respin" (w47's notes) and satisfies `MinNodeVersion`. The bump script refuses a tag below `MinNodeVersion` and prints the release notes, so a respin or resync note is seen before the commit.

**State in an external volume (Brian).**
- **What goes there:** everything the node writes: the chain database (immutable and volatile chunks, the ledger state snapshots, i.e. the LedgerDB) and any other node state, under `/state/db`.
- **The volume:** a named Podman volume (`musashi-node-state`), or a host path the user chooses. It survives `podman kube down`, image rebuilds and weekly bumps, so a new node release resumes from the existing database instead of syncing from genesis.
- **The image itself stays stateless,** as AGENTS.md requires.

**The pod (`deploy/leios-txgen.yaml`, `podman kube play`).**
- **Two containers:**
  - `node`: `cardano-node run --database-path /state/db --socket-path /ipc/node.socket --config /config/config.json --topology /config/topology.json`;
  - `txgen`: the toolbox.
- **The socket:** an `emptyDir` volume at `/ipc`, shared by both containers. That replaces the ssh-forwarded socket, and with it the connection resets of 2026-11-24 (the 8-connection rule, D23).
- **Restarts:** `restartPolicy: Always` for the node.
- **Splitting them:** a separate node pod with a host-path socket directory is the alternative if the two need to restart independently. It is not needed now.

**How users interact with txgen.**
- **Commands, through `podman exec`:**
  - `podman exec -it leios-txgen-txgen run-batch NAME`;
  - `txgen plan …`, `txflow mempool …`;
  - `bash` for a shell.
- **Settings:** environment variables in the kube file, such as `COUNT`, `DURATION`, `LAG`, `MAX_FEES_TADA`, `SUBMITTER` (default `txflow`) and `REPLAY_CONNECTIONS`. They can be overridden per command with `podman exec -e`. `run-batch.sh` is already driven by environment variables.
- **Mounts:**
  - `/work`: run output, read and written;
  - `/data`: optional, the user's own shape tables and timing specs; the packaged proof-of-concept inputs are the default;
  - `/ipc`: the socket.
- **Secrets:** the payment signing key is a Podman secret (`podman secret create musashi-payment keys/musashi-payment.skey`), mounted read-only, so it never sits in the work directory. The db-sync settings for the on-chain checks are a second, optional secret.
- **Later, optional:** a `WAIT_FOR_QUIET=1` setting in `run-batch.sh` that waits for an empty mempool (`txflow mempool`) or the next quiet window in John's 4-hour cycle.

**Order of work.**
1. Packaged mode for the scripts.
2. The flake outputs for txgen, txflow, the scripts and the data, and `scripts/bump-musashi-node.sh`. The first bump moves the pin to `rc-2026w47`.
3. Both images and `deploy/leios-txgen.yaml`, checked here with `statix` and `kubeconform`.
4. In the same flake change, retire the Haskell (D24) and remove GHC, cabal, the Haskell tools and CHaP from the dev shell, so one host-side regeneration cycle covers both.
5. **Host-side (Brian):**
   - build both images and inspect them (`skopeo inspect`);
   - `podman kube play`, then let the node sync into the new volume;
   - run a small batch through the pod before a large one.

**Alternatives considered.**
- **nix2container:** faster builds and pushes, but a new flake input. It is worth it only once images are pushed to a registry often.
- **One image holding the node and txgen:** simpler to load, but the weekly node bump would rebuild the txgen layers too, and the two could not restart separately.
- **Building the node from source:** it pulls in haskell.nix with import-from-derivation and a GHC build. The prebuilt releases are what Musashi's operators run anyway (`nix/cardano-node-leios.nix`).
- **Floating "latest" at build time** (for example `builtins.fetchurl` with no hash): impure, not reproducible, and it silently changes what a rebuild produces.
- **Network files baked in with no override:** rejected, because the book can change them mid-week. They are baked in, pinned and refreshed by the bump script, with a mounted `/config` as the escape hatch.

**Implemented (2026-11-24, 🤖; Brian: "Go ahead and implement D25 packaging").** The Nix code is written and passes everything the agent container can check without building. Building it, loading the images and running the pod are host-side (Brian).
- **Order-of-work steps 1–4 are done:**
  1. **Packaged mode for the scripts:** `LEIOS_TXGEN_WORK` (the working directory) and `KEYS_DIR`. The git guard and the cargo builds apply only in a checkout. Dry runs passed in a checkout and in a simulated package layout.
  2. **Packages:** `nix/txgen.nix`, `nix/txflow.nix`, `nix/leios-txgen-scripts.nix`, a `cardano-cli`-only package, and `scripts/bump-musashi-node.sh`. Its first run moved the pin from `rc-2026w45` to `rc-2026w47`.
  3. **Images and pod:** `nix/images.nix` (both images) and `deploy/leios-txgen.yaml` with `play.sh` and `create-secret.sh`.
  4. **Haskell retired:** `src/`, `app/`, `test/`, `leios-txgen.cabal`, `cabal.project` and `scripts/compare-txgen.sh` removed. The flake lost GHC, cabal, the Haskell tools, the iohk-nix input and the Cardano C libraries.
- **Deviations from the plan above, settled while building:**
  - **Network files are committed** (`nix/musashi/`, about 32 KB, with a `SOURCES` checksum file), not fetched with `fetchurl` at build time. The bump script refreshes them, so a change on the book shows as a git diff, and a mid-week change never breaks a rebuild.
  - **txflow comes from `builtins.fetchGit` at the submodule's commit**, not from the submodule. A flake's source excludes submodule contents, and a new flake input would need its own lock update. Two copies must follow the submodule: `txflowRev` in `flake.nix`, and the patched `Cargo.lock` in `nix/txflow/Cargo.lock` (patch 0002 changes it). `scripts/check-packaging.sh` checks both.
  - **No `/data` mount:** custom tables and timing specs go in `/work`, which is mounted anyway (`-e SHAPE=/work/table.tsv.gz`).
  - **The key secret is a Kubernetes `Secret`** that `deploy/create-secret.sh` pipes into `podman kube play`, holding both the signing key and the address. A plain `podman secret create` holds one file and cannot be mounted as a key directory.
  - **One image tag, `latest`, for both images.** Versions are in OCI labels (txgen, txflow, the Musashi release and the node revision), so the kube file does not change with each bump.
- **Found and fixed:** `scripts/apply-txflow-patches.sh` was no longer safe to run twice with three patches. It took a patch as applied if reversing it alone worked, which fails once a later patch edits the same lines (0003 after 0002). It now compares the submodule's working tree, as a git tree, with the tree after each prefix of the series, using a scratch index. Tested on a clean checkout, a repeat run, one patch applied, and an unrelated edit, which it refuses.
- **Not verified here (needs the host):**
  - Nix evaluation and the builds: `builtins.fetchGit` in pure evaluation, the vendored crates from both `Cargo.lock` files, and txgen's tests in the build sandbox;
  - the images' contents and run-time behavior;
  - Podman's handling of the kube `Secret`, the `emptyDir` socket volume and the `persistentVolumeClaim` named volume;
  - the node's first sync into the volume.

**Verified on the host (2026-12-02, 🤖 from Brian's runs).** Brian built every flake output and both images, and ran the pod with `deploy/play.sh`; `flake.lock` dropped iohk-nix in its own commit. The node synced into the `musashi-node-state` volume, and three batches ran through the pod: a dry run, a 300-transaction smoke batch and a 28,400-transaction, one-hour 25× batch, all accepted and on chain, with the keys from the kube `Secret` and the socket shared through the `emptyDir` ([journal/2026-12.md](journal/2026-12.md)). Two fixes came out of it: `deploy/play.sh` refuses to `--replace` a container outside the pod (it removed the agent's own container on the first run), and `scripts/bump-musashi-node.sh` refuses a release whose notes carry a CAUTION (rc-2026w48). Still not exercised: the on-chain comparisons in the pod (Musashi's db-sync is down) and a bump that needs a resync.

### D24 — txgen in Rust; the Haskell implementation is a reference to check it against, then retired

> [!TIP]
> Retired on 2026-11-24 by D25: the Haskell code and `scripts/compare-txgen.sh` were removed (both are in git history), so the comparison this entry describes can no longer be rerun from the working tree.

**Decision (Brian, 2026-11-24, accepting 🤖's assessment).** Port `txgen` (`plan` and `check`: the shape-table sampler, the timing model, the planner, the spec writer, the report and the fidelity check) from Haskell to Rust, as the crate `crates/txgen` in this repository, and run batches with it. This supersedes D13's choice of language, not its design: the commands, options, spec format, report and fidelity grading stay as D13, D14, D18, D20, D21 and D22 define them.

**Rationale.**
- **One toolchain.** Submission is already Rust (txflow, D23). With txgen in Rust too, the project builds with `cargo` alone. GHC, cabal, the Cardano Haskell Packages (CHaP) repository and the planned haskell.nix image go away, and the image carries two Rust binaries.
- **The port is small and self-contained.** About 2,400 lines of Haskell, with no Cardano libraries: txflow builds the transactions, so txgen only samples, plans and writes YAML.

**Reproducibility: statistical, not bit-for-bit (Brian).** The Rust version need not reproduce the Haskell plans for the same seed; it must produce statistically equivalent plans. It still follows AGENTS.md's rule that the same seed and inputs give the same plan, within the Rust version. Plans from earlier runs stay valid as files under `runs/`.

**Verification: the Haskell is the reference (Brian: "use the Haskell as a check of the correctness of the Rust").**
1. **Independent check:** the Haskell `txgen check` grades plans the Rust writes, and the Rust `txgen check` grades the Haskell's.
2. **Same-seed comparison:** both versions plan from the same tables, timing specs and seeds. Their plan statistics (funding, depth, setup, clean-up, padding, scripts, pool) and fidelity summaries are compared.
3. **txflow:** `txflow check` and an offline `materialise` of Rust plans, as in `scripts/txflow-offline-check.sh`.
4. **Ported tests:** the Haskell property tests (well-formed plans, balanced values, conserved assets, clean-up to one output, burner fixed points, reference-script sizes and fees), ported to Rust.

The Haskell code stays until Brian has reviewed the comparison; removing it, and GHC, cabal and CHaP from the flake, is a separate change.

**Result (2026-11-24, 🤖): the Rust version reproduces the Haskell exactly.** For the same inputs and seed, it writes byte-identical specs, reports and fidelity checks. The spec's header comment is the only difference: it names the Rust version and D24.
- **[scripts/compare-txgen.sh](../scripts/compare-txgen.sh): 71 of 71 cases identical,** including exit codes. The cases cover the proof-of-concept inputs over 5 seeds with the batch settings, every phase switch, deep chains, tiny runs, a 40,000-transaction plan, and 6 random edge-case tables.
- **`check --manifest` on all 10 recorded runs under `runs/`: identical** for the two versions. That includes a dry run of `scripts/run-batch.sh` with the Rust `txgen`, in which txflow materialised all 10,746 transactions.
- **Recorded plans:** the Rust version replans 8 of 9 exactly. The ninth (`smoke20`) came from the earlier phase-1 planner, which the current Haskell does not reproduce either.
- **Exact reproduction needed one more piece than planned.** Besides SplitMix64, the report's decimal formatting had to copy Haskell's `showFFloat`, which rounds ties to even on the shortest decimal (lessons-learned, 2026-11-24).
- **Tests:** the 27 Rust tests pass, along with `cargo fmt --check` and `clippy -D warnings`.

Because the outputs are identical, the statistical comparison D24 asked for holds trivially, and everything already validated for the Haskell plans holds for the Rust ones (txflow acceptance, fidelity, on-chain shape).

**Alternatives considered.**
- **Keep Haskell.** It works, but means two toolchains and a haskell.nix image build for a component that uses no Cardano libraries.
- **Put txgen inside txflow as a patch.** Rejected: the generator is this project's, not Will's team's. It depends on txflow only through the spec format.
- **Exact reproduction of the Haskell output** (the same random number generator, rounding and floating point everywhere). Not required (Brian). The Rust version does reimplement the Haskell's SplitMix64 generator, which is cheap; where the two versions agree exactly, the comparison is sharper.

## 2026-11-23

### D23 — Submission client in Rust, inside txflow (`replay`, N2C first), not in Haskell

**Decision (Brian, accepting 🤖's proposal).** Replace the `cardano-cli` stopgap ([scripts/submit-manifest.sh](../scripts/submit-manifest.sh)) with a Rust submitter that keeps its connection to the node open, written as part of txflow, not as a Haskell client. This supersedes the "custom Haskell client" in D11's **Submission** paragraph and the dedicated client D19 deferred.
- **Shape.** It implements txflow's own unbuilt `replay` and `fund` (txflow `specs/spec.md` FR-016 to FR-022), reading the manifest and schedule through txflow's types.
- **Transport.** The first transport is node-to-client (N2C) LocalTxSubmission (FR-019): it reports the node's accept or reject with a reason, which the retry policy needs. Node-to-node (N2N) TxSubmission (FR-018) comes later, if transactions should enter through several relays.
- **Retries** for missing inputs, as in `submit-manifest.sh`, are an opt-in setting. txflow deliberately submits descendants of rejected transactions, for edge-case experiments (spec § Edge Cases), so retries cannot be the default.
- **Events and outcomes.** One JSON line per event (FR-020) and an outcome per transaction (FR-021). Inclusion would come from observation in the same process, replacing slow address queries.
- **Route.** A patch in `patches/txflow/` (D15), then offered upstream. Before much is written, Brian checks with txflow's maintainers whether they accept an N2C client built on Pallas, since their research note D3 plans transports on leios-tools' `net-core`, which is TCP-only.

**Rationale.**
- **Per-process costs.** Each `cardano-cli` call takes about 0.5 s in start-up and handshake. The stopgap hides this with up to 128 background jobs, but bursts still lag: setup transactions averaged 5 s late, and there was an unexplained 40 s scheduler stall on 2026-11-23.
- **Ordering.** One LocalTxSubmission connection has one transaction in flight and replies in about one ledger validation. It should sustain far more than 2.8 tx/s, and it keeps parents ahead of their children.
- **Reuse.** txflow already parses the manifest and schedule and depends on Pallas, which ships an N2C LocalTxSubmission client (`pallas-network`). A Haskell client would have to re-read txflow's manifest, needs the `leios-prototype` cardano-api for Dijkstra (AGENTS.md's open question), and could not be upstreamed.
- **A gap they already specified.** txflow's own relay bridge (`scripts/relay-bridge.mjs`) also runs `cardano-cli` per transaction, so this fills a gap its maintainers have specified.

**Alternatives considered.**
- **Haskell on cardano-api or ouroboros-network** (cardano-node's `bench/tx-generator` as the model). Protocol compatibility is guaranteed when it is built from the `leios-prototype` branch, but it needs a heavy haskell.nix build, duplicates txflow's types and cannot go upstream.
- **Keep the bash stopgap.** It works at today's rates (10,816 of 10,816 transactions on chain on 2026-11-23), but not much faster, and its timing is coarse.
- **N2N first**, as txflow's D3 plans. It gives no reject reasons, so retries would depend on chain observation.

**Risk, settled by a spike first.** ❓🤖 **SCRUTINY:** whether `pallas-network` negotiates the Leios-prototype node's N2C handshake and wraps a Dijkstra transaction with the era tag that node expects. The spike submits one manifest transaction to Musashi's socket and prints the verdict.

**Spike result (2026-11-23, same day): the risk is settled; it works.**
- **Handshake.** The Musashi node (rc-2026w45) offers only N2C version 23, and `pallas-network` 1.4.0's `v10_and_above` table negotiates it in 76 ms.
- **Submission.** On one connection, a Dijkstra transaction with era tag 7 was accepted in 39 ms. The already-included `t000001` and a duplicate were each rejected in 39 ms.
- **Reject reasons.** Pallas 1.4.0's typed decoder stops at Conway (`ShelleyBasedEra` ends at 6), so a Dijkstra reject fails to decode. The spike reads rejects through `GenericClient<EraTx, RawReject>` with a raw-CBOR type. `AllInputsAreSpent` arrives as `[[7, [[3]]]]`, matching cardano-cli's `DijkstraApplyTxError (AllInputsAreSpent :| [])`.
- **Consequence for the real client.** It needs a small decoder of its own for the reasons the retry policy acts on (`AllInputsAreSpent`, `BadInputsUTxO`), or a Pallas upgrade that knows Dijkstra.

**Second spike (2026-11-24): observation and throughput.**
- **UTxO lookups.** LocalStateQuery `GetUTxOByTxIn` (era 7) answers for 1 to 3,016 inputs in about 80 ms per acquire–query–release cycle. Inclusion can be observed by polling the outputs we wait for, without ChainSync or Leios block decoding.
- **Mempool lookups.** LocalTxMonitor `HasTx` works only with the era-wrapped id `[7, txid]`. Pallas 1.4.0's typed call sends text, and the node drops the connection, so the client encodes it itself.
- **Pool size.** Throughput scales with connections up to 8 (25/s with 1, 181/s with 8, latency unchanged) and fails at 16. The client should use a small pool (≤ 8), assigning each dependency chain to one connection.
- **Implication.** The client needs its own CBOR in three places, all small: Dijkstra reject reasons, `HasTx`, and the UTxO reply's keys. The rest of Pallas's N2C stack (multiplexer, handshake, LocalTxSubmission, LocalStateQuery framing) works unmodified.

**Go-ahead and scope (Brian, 2026-11-23 evening Mountain Time).**
- **Upstream.** Will (txflow) is fine with an N2C client on Pallas. It is a second, optional submission method: txflow's existing route stays.
- **First version:**
  - `fund`, and `replay` over N2C LocalTxSubmission;
  - a pool of at most 8 connections, each dependency chain kept on one connection;
  - inclusion observed by polling the awaited outputs (`GetUTxOByTxIn`);
  - outcomes limited to included, rejected (with reason) and not seen.
  Classifying lost conflicts, orphans and lost references, and N2N submission, come later.
- **Robust to a full mempool.** John's workload pauses periodically and will move to this client once it is in production. The client must nevertheless behave well when the mempool is full (`batch-lag60`, journal 2026-11-24):
  - a bounded wait per submission;
  - final rejections never hold a connection;
  - setup transactions confirmed on chain before the workload is released;
  - mempool size and capacity (LocalTxMonitor `GetSizes`) checked before starting and recorded with each outcome.
- **Pool size and connection handling (Brian and 🤖, same evening).** The resets in `batch-lag60` came from the ssh socket forward failing to open new connections to the node's socket while the mempool was full, not from the node dropping established ones. Production runs on the node's own host, with no forward, but the client should handle dropped connections either way:
  - default 4 connections, configurable up to 8 (4 gave 100 tx/s in the spike, against about 3 tx/s needed at 10k/1 h and 25–50 tx/s for John's load);
  - connections opened one at a time, with backoff, and reopened the same way after a failure;
  - a transaction in flight on a connection that dies is "unknown": the client checks for it (mempool `HasTx`, then its outputs) before resending.

**Implemented (2026-11-24, 🤖).** [patches/txflow/0002](../patches/txflow/0002-Add-fund-and-replay-over-N2C-LocalTxSubmission.patch) adds `txflow fund` and `txflow replay`. Its design note is `specs/replay-n2c.md` inside the patch, in txflow's own style, for Will's team.
- **CI.** It passes txflow's CI checks (fmt, clippy `-D warnings`, 221 tests, 12 of them new).
- **Delivery.**
  - [scripts/run-batch.sh](../scripts/run-batch.sh) uses it with `SUBMITTER=txflow`; `cli` stays the default.
  - [scripts/submit-manifest.sh](../scripts/submit-manifest.sh) now caps its own node calls at 8 (`NODE_SLOTS`, Brian's limit for every method).
- **Deviations from the scope above, settled while building:**
  - **One socket per run.** Several N2C targets would need one pool per node.
  - **Missing inputs.** A rejection counts as one about missing inputs when any error names them: a missing input brings knock-on errors, such as value not conserved, with it.
  - **Resends.** A transaction left unknown is sent again only after two polls find it in neither the mempool nor the chain.
  - **Time 0 is when the tip reaches the start slot**, as in `submit-manifest.sh`. The tip moves only with blocks, so time 0 can be up to one block interval late.

**Mempool watch moved into txflow (Brian, 2026-11-24: "Put it in txflow as patch 0003").** [patches/txflow/0003](../patches/txflow/0003-Add-mempool-command-sizes-and-census-over-N2C-LocalT.patch) adds `txflow mempool`, which took over the spike's two remaining diagnostics, `sizes` and the mempool census. Everything else the spike did was already in patch 0002, so its code was removed; [spikes/n2c/README.md](spikes/n2c/README.md) maps each part to where it went.
- **Why in txflow:** it shares the connection code and the LocalTxMonitor codec with `replay`, and is useful to anyone running replay on a shared testnet.
- **The rejected alternative** was a standalone tool in `scripts/`, so that Will's team would receive nothing beyond the agreed `fund`/`replay`.
- **Connections:** it uses one connection, within the 8-connection rule.

### D22 — Phase 3: Plutus cost through txflow's burner, a reference-input pool, plain stand-ins for datum outputs

**Context.** txflow at our pin (`5c0b0c2`, unchanged upstream on 2026-11-23) builds three of the constructs phase 3 needs: a per-transaction script `cost`, which it realizes as a run of its burner script; `reference_script: { bytes: N }` on outputs; and `reference_inputs`. It has no `datum` and no `validators`, and outputs can only go to wallets, not to script addresses.

**Decisions (🤖, within D13 and D19; for Brian's review).**
1. **Execution units go to txflow's burner** (D13's `cost` route). A row with execution units gets `cost: { cpu, mem }` in absolute units, placed where the burner can actually reach (`burnerCost` in [src/Leios/TxGen/Plan.hs](../src/Leios/TxGen/Plan.hs)):
   - Planning uses the burner's affine cost model, calibrated under Musashi's PlutusV3 cost model (base 7,576,215 steps and 38,164 memory units; hashing about 20,000 steps per unit; counting 239). A target is clamped to the burner's floor and to `maxTxExecutionUnits`, then rounded down to a reachable point. Steps are raised only below 239 steps per unit; memory only above about 20,000 steps per unit.
   - The point is then re-solved until it no longer moves, so txflow's own solver lands on it. Result: 3,387 of 3,387 runs measured exactly as planned.
   - txflow adds a burner-locked fuel input to each script transaction, so the plan gives the row one ordinary input fewer, keeping at least one. `n_inputs` stays exact except for script rows with one input (2.5% of transactions).
2. **`n_script_inputs` is graded `limited`.** txflow runs one burner per transaction, so the realized value is 0 or 1, against a mainnet mean of 0.67. The new grade reports the KS distance but does not fail the check, and the column is left out of the correlations. This reaches beyond D18's rule that only unrealized columns are exempt. **Open for Brian:** keep the exemption, or treat multiple script inputs as a txflow patch to make.
3. **Reference scripts come from a pool, read as reference inputs.** Pool transactions (`rNNNNNN`, label `setup`, released with the minting setup) create reference-script outputs. Each workload transaction reads its row's `n_ref_scripts` of them:
   - Sizes: n − 1 multiples of 512 bytes plus one multiple of 512 plus 256 (`refScriptSizes`). The total therefore lands in the middle of the row's 512-byte bin, and `ref_script_bytes` is graded at 512-byte resolution.
   - The pool holds one output per (size, copy) that some transaction reads, packed largest-first into transactions of at most 15,400 bytes. At 10k/1 h that is 29 transactions, 411 KB and about 1,800 tADA locked, which clean-up recovers.
   - Mainnet counts scripts on spent inputs as well as reference inputs (both pay the reference-script fee). We realize all of them as reference inputs, so the fee basis matches but the spent/read split does not.
   - Script identities and reuse remain unmodeled (D6).
4. **Datum-only reference inputs read plain outputs.** One pool transaction makes as many plain outputs as the largest row needs (9 at 10k/1 h). The count and the reference-input lookup are realized; the datum bytes are not, because txflow has no datums. When txflow gains `datum`, these outputs get inline datums.
5. **Not realized:**
   - `n_outputs_script_address`, because txflow's `to:` is a wallet;
   - `witness_script_bytes`: every script transaction carries the burner (≈204 bytes) and minting transactions carry their time-lock scripts, but mainnet's witness scripts are not matched;
   - Plutus V1/V2 differences (D12).
   Padding still brings sizes to mainnet's.
6. **Fees and funding.**
   - A workload transaction's fee bound adds 110% of the tiered reference-script fee (15 lovelace per byte, ×1.2 every 25,600 bytes).
   - The funding bound adds txflow's fuel (874,930 lovelace plus the execution fee per script transaction) and its shared collateral.
   - Clean-up spends pool outputs at most 150,000 reference-script bytes per transaction (`maxRefScriptSizePerTx` is 204,800).
   - txflow's collateral output stays at the run address; the run-key recovery step sweeps it.
7. **`--no-scripts`** turns phase 3 off. The plan is then byte-identical to phase 2.
8. **Offline validation uses Musashi's protocol parameters.** [scripts/txflow-offline-check.sh](../scripts/txflow-offline-check.sh) uses [data/musashi-pparams.json](../data/musashi-pparams.json), a snapshot of `cardano-cli dijkstra query protocol-parameters` from 2026-11-23, by default. The demo context's inline parameters lack cost models and execution prices.

**Alternatives considered.**
- *Implement `always_succeeds` validators and datums in txflow* (D13's `--scripts=validators`). This would realize script addresses, several script inputs and datums, but it is a substantial patch, and the burner already matches the execution budget, which is the load that matters for Leios.
- *One dedicated reference-script output per reading transaction.* At 10k/1 h this would lock about 14,000 tADA and add about 900 setup transactions at time 0, instead of 1,800 tADA and 29.
- *A geometric size grid.* Rejected: it misses mainnet's point masses (for example, 22,263 bytes on 18% of reference-script transactions) by up to the grid ratio.

**Validation (10k transactions, 1 h).**
- `txflow materialise` builds every transaction, and all 7,660 padded transactions reach their target.
- The fidelity check passes. With the manifest:
  - exact: `exunits_mem` (KS 0.023), `exunits_steps` (0.014), `n_ref_scripts`, `ref_script_bytes` and `n_reference_inputs_datum_only`;
  - approximate: `size_bytes` (KS 0.073);
  - limited: `n_script_inputs` (0.205).
- The funding bound (21,436 tADA) is 2.3 tADA above txflow's converged requirement.

### D21 — Optional clean-up; 1-hour batches as the deployment pattern; funding raised

**Decisions (Brian).**
- **`txgen plan --no-cleanup`** omits the clean-up phase (D14 stays the default). Leftover outputs, with their tokens, stay at the run address, and the run-key recovery step is unnecessary. Rationale: Musashi will be respun from genesis next week, so conserving or recycling tADA may be pointless.
- **Deployment pattern:** repeated 1-hour batches. Longer runs (txflow schedule cap patched to 30 days, D16) stay supported.
- **Funding:** Brian will raise the run wallet to 200,000 tADA later on 2026-11-23. The current 49,995 tADA suffices for smoke tests. This addresses the D20 funding question for 1-hour batches (10,000 transactions over 1 hour lock about 12,700 tADA) without changing the planner.

### D20 — Phase 2: synthetic native assets, setup minting, clean-up burning

**Decision (🤖, while Brian was away; for his review).** Implemented in [src/Leios/TxGen/Plan.hs](../src/Leios/TxGen/Plan.hs) and [src/Leios/TxGen/Txflow.hs](../src/Leios/TxGen/Txflow.hs). Native assets are on by default; `--no-assets` gives phase-1 plans, identical to before.
- **Synthetic tokens.** 16 txflow time-lock policies (`p01`–`p16`, `after_slot` 1–16, no signature needed) and asset names `a<id>`; 10¹² units minted per asset so repeated splitting never runs out. Consecutive ids share a policy in blocks of 32 (`assetPolicy`), so outputs carry few policies, as mainnet multi-asset outputs mostly do. ❓🤖 **SCRUTINY:** the shape table does not record policies per output. Before the blocking, each asset had its own policy, which inflated asset outputs by about 31 bytes per entry and pushed one unpadded transaction 1,570 bytes over its mainnet size.
- **Rows with asset outputs** (`A` outputs, `E` entries, `M` mints). The row's `E` entries are placed round-robin over a set `S` of distinct assets: every asset in `S` is placed, no output repeats one, and nothing leaks into `change`. `S` is the `M` minted assets plus token inputs holding `⌈E/A⌉ − M … E − M` distinct assets. Further input slots are filled with token inputs while the distinct assets stay within that budget, as mainnet spends asset UTxOs as ordinary inputs; this cut funding sources from 1,119 to 305 on a 2,000-transaction plan. Holdings from several inputs are merged per asset. A row's change output may carry assets; txflow gives `change` whatever the listed outputs leave, which by construction is exactly its planned share.
- **Burn rows** (mint entries but no asset outputs; 6 of 5,000 rows): consume a token input holding exactly `M` assets and burn all of it.
- **Setup phase** (label `setup`, released at 0 ms; the workload is shifted by `pcSetupLeadMs`, 120 s): when no ready token output fits, a setup transaction mints one from a funding source. Its ADA change joins the plain pool.
- **Clean-up** (D14) burns every leftover token, at most 150 entries per transaction, so only ADA is consolidated.
- **Limits.** At most 200 entries per output, under Musashi's `maxValueSize` of 5,000; this clips 1 of 5,000 rows. Mints beyond a row's entries are dropped (2 rows). The report counts both.
- **Values.** Minimum ADA for outputs with assets uses `(230 + 31 × policies + 17 × entries) × coinsPerUtxoByte × 1.25`.
- **Size estimate** extended with calibrated asset terms: per output 30.6 bytes per policy and 14.2 per entry on average; per mint 42.9 per policy and 16.5 per entry. Fitted on 3,000 unpadded builds (`--no-padding`), 1,726 of them with assets. Entry bytes are computed exactly (1 + name length + the quantity's CBOR width): average per-entry terms undershot at 100,000 transactions, where asset names have more digits, and txflow rejected one padding target (1,603 bytes for a 1,625-byte transaction). On the 3,000 calibration builds the exact estimate is never below the built size (median +10 bytes).

**Result** (10,000 over 1 hour, seed 42, txflow-built):
- **Fidelity passes:** `n_outputs_with_assets`, `n_asset_entries` and `n_mint_entries` exact (KS ≤ 0.0033); all 21 pairwise correlations exact; size approximate (KS 0.067, built mean 1,245.0 vs 1,248.1); timing 0 scales outside its band.
- **txflow** checks and materialises all 10,253 transactions: 595 mint 5,525 assets; burns 8,411 (clean-up and burn rows).

**Open for Brian.**
- **Funding.** Recoverable by clean-up, so not spending under the standing approval, but a run must have it at hand; the wallet holds 49,995 tADA. Fee reserve is now 110% of the linear fee at each transaction's size bound (was a flat 16,384-byte worst case), and ADA-only minimum ADA is 1.2 tADA (was 2).
  - 10,000 over 1 hour: 12,673 tADA locked (was 22,469 with the flat bounds).
  - 100,000 over 1 day: 154,906 tADA in 39,182 sources (was 270,035). Depth cap 400 instead of 50: 17,274 sources, 113,278 tADA. ADA-only (`--no-assets`): 4,752 sources, 83,057 tADA.
  - **Main cause:** outputs holding assets accumulate (45,992 leftovers), because only asset transactions spend them, starving the plain pool.
  - **Options, each a trade-off:** let non-asset transactions spend token UTxOs and burn the tokens (`n_mint_entries` no longer exact); a higher depth cap (longer orphan cascades); top up between runs from the faucet; or shorter, separately funded runs.
- **Tokens leaving the pool.** Non-asset rows never take token inputs, so tokens never move into an asset-free transaction.
- **The policy-block size of 32** is an assumption.

**Alternatives considered.**
- Mint every asset a row needs in that row: makes `n_mint_entries` wrong for 96% of asset rows.
- Let `change` absorb unplaced tokens: adds unplanned asset outputs and entries.
- One policy per asset: inflates sizes, as above.

### D19 — Sequence: feature-complete before scaling

**Decision (Brian).** After the fidelity check (D18), build phase 2 (native assets) and then phase 3 (Plutus, reference scripts, datum-only reference inputs). Only then do another Musashi run or replace the `cardano-cli` submission stopgap with a dedicated client (node-to-client or node-to-node).

**Rationale (Brian).** A feature-complete capability should come before scaling.

**Alternative considered.** 🤖 proposed a medium Musashi run (1,000 transactions over 1 hour) and the submission-client decision before phases 2 and 3, to get live-network observations sooner.

### D18 — Fidelity check: KS per column, correlations, wavelet-variance timing band, built sizes

**Decision (🤖, implementing AGENTS.md's ground rule "Validation is part of the pipeline"; thresholds for Brian's review).** `txgen check` (and the report of `txgen plan`) assesses a plan with [src/Leios/TxGen/Fidelity.hs](../src/Leios/TxGen/Fidelity.hs). `check` exits non-zero when the verdict is fail.
- **Columns.** The two-sample Kolmogorov–Smirnov (KS) statistic between the weighted table and both the *sampled* and the *realized* values (the plan's emitted values, or txflow's built sizes with `--manifest`). Grades for realized columns: *exact* when KS is at most the α = 0.01 sampling-noise bound `1.628 √((n + m)/(n m))`, *approximate* up to 0.10, *off* beyond. Columns the current phase does not generate are *not realized*, with their gap still shown.
- **Joint structure.** Pearson correlation of `log(1 + x)` between pairs of realized columns, weighted table vs realized. Exact up to 0.05, approximate up to 0.10.
- **Timing.** Haar wavelet variance of arrival counts at dyadic bin widths from 1 s, compared with the range over 39 independent simulations of the same timing spec at the same count and duration. Pass when at most 10% of scales (at least 1) fall outside. A Poisson reference is shown.
- **Built sizes** (with `--manifest`): padded transactions reaching their target, the largest overshoot, and the mean excess of unpadded transactions over their mainnet size.

**Verdict.** Pass when no realized column or correlation is off, the timing passes, and every padded transaction reaches its target.

> [!TIP]
> 2026-12-09: the timing comparison no longer decides the verdict; see D30.

**Alternatives considered.**
- Comparing means only (the earlier report): it hides shape differences.
- Fano factors for timing: they are distorted by the diurnal cycle and trend.
- Comparing timing against mainnet directly: the timing spec (D10) is the contract for arrivals; its fit to mainnet is documented in the journal.

**First result (10,000 transactions over 1 hour, seed 42): fail, on `size_bytes` alone** (KS 0.185 with txflow's built sizes; bound 0.028). Everything else realized is exact, including all six correlations; timing has 0 of 8 scales outside the band. The cause is txflow's mandatory attribution metadata (CIP-20 label 674: `txflow/1 cli`, spec hash, run ID; about 100 bytes with the auxiliary-data hash it forces into the body). It sets a minimum built size of 307 bytes (1 input, 1 output) against about 200 on mainnet; 19.4% of the shape table's rows are below 307 bytes. **Open for Brian:** patch txflow to make attribution optional for txgen runs, or accept the gap. The attribution exists so mempool monitors on shared testnets can recognize txflow traffic.

> [!TIP]
> **Resolved 2026-11-23 (Brian: "Don't worry about the extra metadata needed by txflow, but investigate other discrepancies").**
> - **Attribution is accepted overhead and excluded from size comparisons.** [src/Leios/TxGen/Manifest.hs](../src/Leios/TxGen/Manifest.hs) measures it exactly from each built transaction's CBOR: 67–72 bytes beside other auxiliary data, and 102–107 when it is the only auxiliary data, because it then brings the whole map and the body's 35-byte hash.
> - **Second discrepancy, found by excluding it.** txflow builds leaner transactions than mainnet (enterprise addresses, one signature), so padding to the mainnet size left many transactions *under* their size. The planner now pads to mainnet size + attribution (70) − mean padding overshoot (36), and pads only when that lands nearer the mainnet size than leaving the transaction unpadded (`choosePad` in [src/Leios/TxGen/Plan.hs](../src/Leios/TxGen/Plan.hs)).
> - **Result** (10,000 over 1 hour, seed 42, txflow-built sizes): **verdict pass**. `size_bytes` is approximate, KS 0.079 (from 0.185), mean 1,244.7 vs 1,248.1. Padded transactions' attribution-free size minus mainnet size: median +5, middle half −15 to +23 bytes. Unpadded ones: median −26.
> - **Residual.** Granularity: 64-byte padding chunks, and the all-or-nothing cost of creating auxiliary data. KS is sensitive to it because mainnet sizes cluster at exact values. **Open for Brian:** keep KS for size, or grade size at txflow's padding resolution (for example, KS on 64-byte bins).

> [!TIP]
> **Decided 2026-11-23 (Brian):** grade `size_bytes` at 64-byte resolution (KS on 64-byte bins), txflow's padding granularity. Every other column is graded at its exact values. Result with txflow-built sizes:
> - 10,000 over 1 hour: KS 0.067, approximate, pass.
> - 100,000 over 1 day: KS 0.067, approximate, pass; 84,176 padded, all reaching their target; timing 1 scale outside its band, within the allowance.

### D17 — Musashi access: Leios-prototype cardano-cli, a forwarded socket, and a local run key

> [!TIP]
> Superseded in part on 2026-11-24 by D25: the node and `cardano-cli` follow the latest weekly Musashi release (moved by `scripts/bump-musashi-node.sh`, which refuses a tag below `MinNodeVersion`), no longer the Operations Book's recommended week.

**Decision (Brian; implementation 🤖).**
- **Binaries.** The dev shell's `cardano-cli`/`cardano-node` are upstream's prebuilt Leios-prototype release **`rc-2026w45`** (input-output-hk/ouroboros-leios GitHub Releases, musl-static tarball), packaged by [nix/cardano-node-leios.nix](../nix/cardano-node-leios.nix).
  - **Provenance.** Adapted from bwbush/ouroboros-leios-exploration's derivation; arc-leios-ha (`baselining/runtime/bundle.nix`) uses the same tarballs.
  - **Pin and checks.** x86_64-linux SRI `sha256-aMt3AlviVc9GvuFoa9qqfbYzCEoUAmPLrse5+n1bs4E=` (upstream's own `.sha256`, verified 2026-11-23). The install check requires `cardano-cli --version` to report `intersectmbo/cardano-node` rev `7b8ca5a178ee47a6f34be88de299ce936588bf9d` (branch `leios-prototype`, per the release tag's `flake.lock`). No new flake input, so `flake.lock` is unchanged.
- **Mainnet binaries off PATH.** The 11.1.3 binaries (`cardano-node-bin`) leave the shell's PATH, because both provide `cardano-cli`. They remain a package output.
- **Node access.** Brian forwards a Musashi node socket to `musashi.socket` in the repository root (git-ignored). Use it with `CARDANO_NODE_SOCKET_PATH=$PWD/musashi.socket` and `--testnet-magic 164`.
- **Run key.** A payment key pair and enterprise address generated locally with `cardano-cli`, in `keys/musashi-payment.{skey,vkey,address}` (git-ignored, mode 600), to be funded with tADA by Brian. The signing key never leaves `keys/`.

**Why `rc-2026w45`.** Musashi's live `config.json` requires `MinNodeVersion` `11.2.0.164-rc-2026w44`, and the Musashi Operations Book recommended `rc-2026w45`. Both were checked on 2026-11-23: the first directly, the second via a subagent reading the book. Later releases (w46, w47) exist and upstream notes say they interoperate with w45. A mismatched week can sync and then reject blocks, so the pin follows the network, not the newest tag.

**Alternatives considered.**
- Build from source (`github:input-output-hk/ouroboros-leios/<tag>#cardano-cli-static`): needs haskell.nix with import-from-derivation and cache.iog.io, and is x86_64-linux only.
- Keep the mainnet 11.1.3 `cardano-cli`: `cardano-cli latest` is Conway, and Musashi needs the Dijkstra-era `cardano-cli dijkstra` commands.

**Network facts (checked 2026-11-23).** Magic 164; system start 2026-10-18T00:00:00Z (after the 2026-10-20 respin); configuration and genesis files at <https://book.play.dev.cardano.org/environments-pre/leios/>; bootstrap relay `leios-node.play.dev.cardano.org:3001`.

### D16 — Conforming to txflow as implemented: what txgen adapts and what we patch

**Context.** Running txgen plans through txflow's `check` and `materialise` (vendor/txflow at `5c0b0c2`) showed where txflow's code diverges from its specification.

**Decisions (🤖, within D11 and D15; for Brian's review).**
1. **Inline datums are opt-in** (`txgen plan --inline-datums`, off by default). txflow's IR (`crates/txflow-core/src/ir.rs`) says "No datums. Unknown fields are rejected", although `specs/data-model.md` lists `datum`. When datums are off, the report lists `n_outputs_inline_datum` as not realized.
2. **Metadata above 8,000 bytes moves into padding.** txflow's code caps metadata at 8,192 encoded bytes. Its `pad_bytes` padding is also auxiliary data (label 1023), so the transaction's size, and therefore its load, is unchanged; only the split between labels differs. This affects about 0.1% of transactions; the report counts them.
3. **Padding targets are capped 80 bytes below `maxTxSize`.** txflow pads in 64-byte chunks, overshooting a target by up to 70 bytes (measured), so a mainnet target near 16,384 bytes would otherwise build an oversized transaction.
4. **The one-hour schedule cap is patched** (D11 says ignore it): [patches/txflow/0001-Allow-schedule-offsets-up-to-30-days.patch](../patches/txflow/0001-Allow-schedule-offsets-up-to-30-days.patch) raises `MAX_OFFSET_MS` to 30 days and passes txflow's own CI checks (fmt, clippy `-D warnings`, 209 tests). It is a candidate upstream PR. `MAX_SENDS` (200,000) is kept: raising it to 10 million made txflow's cap test allocate every send, and 200,000 already covers runs of up to 200,000 transactions.

**Rejected alternative for (2) and (4).** Patching txflow for every limit. The metadata cap has a lossless planner-side workaround, so a patch would add upstream surface for no fidelity gain. The schedule cap has no planner-side workaround short of splitting runs into one-hour specs.

### D15 — txflow as a git submodule; changes as idempotent patches; Rust from nixpkgs

> [!TIP]
> Superseded on 2026-12-04 by D27: the patches were merged upstream (txflow v0.4.0), and the submodule and `patches/txflow/` were removed. The Rust toolchain choice stands.

**Decision (Brian).**
- **Submodule.** txflow is vendored as a git submodule at `vendor/txflow` (<https://github.com/input-output-hk/txflow>), first pinned at `5c0b0c2632ee98afe50ad79dc130b5ff3727e273` (2026-11-05, "Spec: reference scripts on outputs"). Moving the pin is its own commit, with the reason.
- **Patches.** Any change to txflow is a patch in `patches/txflow/NNNN-*.patch` (written with `git format-patch`), applied to the submodule's working tree by [scripts/apply-txflow-patches.sh](../scripts/apply-txflow-patches.sh). Already-applied patches are skipped and a conflict stops the script, so it is safe to rerun. Format-patch files can later become commits on a branch for an upstream PR.
- **Rust tools.** The dev shell gains `rustc`, `cargo`, `rustfmt`, `clippy` and `rust-analyzer` from nixpkgs (🤖 proposal).

**Rationale.** A submodule pins the exact txflow revision our plans target (D11) and makes its sources, tests and CLI available locally. Patches keep our changes visible, reviewable and ready to upstream, rather than buried in a fork.

**Toolchain choice.** txflow has no `rust-toolchain` file and its CI uses `dtolnay/rust-toolchain@stable`, so one nixpkgs-pinned stable toolchain suffices; rustup or fenix would add a second toolchain manager for no gain (lessons-learned-bwb `lessons/nix-flakes.md` § 2).

**Deliberately omitted.** The `wasm32-unknown-unknown` target (only for `txflow-wasm`, the browser build of its spec check) and Node 22 (only for its relay bridge). Adding wasm would need rust-overlay or fenix.

**Upstream constraint.** txflow's CI (`.github/workflows/ci.yml`, job `authorship`) rejects PR commits, branch names and titles carrying co-author or session trailers, "generated by" lines or emojis.

### D13 — txgen: a pure planner library and CLI that emits txflow experiment specs

> [!TIP]
> Superseded in part on 2026-11-24 by D24: txgen is now Rust (`crates/txgen`); the design here stands.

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

> [!TIP]
> Superseded on 2026-11-23 by D23: the submitter will be Rust, inside txflow.

**Open.**
- Whether txflow's `always_succeeds` validators burn their declared budget. Brian says they do, but no implementation was found under that name in txflow's Rust sources on `main` (2026-11-23); the burner (`crates/txflow/src/burner.rs`) exists.
- Which execution-unit ratios such validators can reach.

### D10 — Timing model: interpretable layered Poisson rate, fitted by SQL, stored as YAML

**Decision (Brian).** Arrivals are Poisson with rate = `mean_rate` × diurnal × layers, where:
- diurnal is a single cosine with an `amplitude` and a `peak_hour_utc`;
- each layer is a log-scale Ornstein–Uhlenbeck multiplier given as a `timescale_s` and a typical ×/÷ `factor` (4 layers: 1 h, 4 h, 2 days, 10 days);
- `episodes` is empty by default. Mainnet's epoch 660 burst is reported only as a commented-out opt-in stress scenario.

The spec is a hand-editable YAML file (`timing_schema_version: 1`). [sql/timing.sql.in](../sql/timing.sql.in) computes every parameter, and [scripts/extract-timing.sh](../scripts/extract-timing.sh) writes the YAML with the rendered SQL embedded (D3). The first fit is [data/poc/timing.yaml](../data/poc/timing.yaml).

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
