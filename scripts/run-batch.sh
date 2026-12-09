# shellcheck shell=bash
# One batch on Musashi, end to end: plan, materialise, fidelity check, submit,
# wait for inclusion, sweep the run address back to the wallet, summarize.
#
# Usage (from the repository root, inside `nix develop`, with a node socket):
#   bash scripts/run-batch.sh NAME [extra tx-mimic plan options ...]
# or, in the tx-mimic image (design/design-history.md D25), `run-batch NAME ...`.
#
# Two directories: the install root (this script's parent: the repository, or
# share/tx-mimic in the package), which holds scripts/, sql/ and
# data/; and the working directory TX_MIMIC_WORK [the install root], which
# holds runs/, keys/ and the default node socket. In a checkout they are the
# same, so nothing changes there.
#
# NAME becomes the run directory runs/YYYY-MM-DD-NAME (the local date; it must not
# exist yet) and the txflow experiment tx-mimic-NAME. Extra arguments are
# passed to `tx-mimic plan` and `tx-mimic check` (for example --no-cleanup or --max-depth 30).
#
# Environment (defaults in brackets):
#   COUNT [10000]  DURATION [1h]  LAG [300s]  workload size, length and output lag
#   SEED [seconds since the epoch at start]
#   START_DELAY_SLOTS [300]  slots between the context's tip and the schedule's start;
#                  it must cover the wallet query (about 2 min), plan and materialise
#   MAX_FEES_TADA [9000]  abort before submitting if the manifest's fees reach this
#                  (AGENTS.md: runs under 10,000 tADA unrecovered need no extra approval).
#                  The burner fuel txflow funds for script transactions is reported
#                  beside the fees: it comes back as each script transaction runs, but
#                  stays at the burner script for any that never does (stranded-fuel.sh)
#   WORKLOAD [mainnet]  the packaged workload (D29): `mainnet` (data/poc/), or
#                  `plutus-linear` or `plutus-squared` (data/plutus-*/: the same
#                  mainnet rows, reweighted toward heavy Plutus execution)
#   SHAPE [data/<workload>/tx_shape.tsv.gz]  TIMING [data/<workload>/timing.yaml]
#                  (in the install root); set both to use your own tables
#   TXFLOW [built by scripts/txflow.sh]  in a checkout, txflow at the release
#                  pinned in nix/txflow.json (D27); the package sets it
#   TX_MIMIC [$CARGO_TARGET_DIR or target, /release/tx-mimic]  tx-mimic (Rust; D24); in a
#                  checkout, built with cargo before every run (a no-op when it is up
#                  to date); the package sets it
#   KEYS_DIR [WORK/keys]  musashi-payment.skey and musashi-payment.address
#   CARDANO_NODE_SOCKET_PATH [WORK/musashi.socket]
#   SUBMITTER [txflow]  `txflow`: `txflow fund` and `txflow replay` over N2C (D23),
#                  (txflow 0.4.0 or later); the plan's
#                  releases are then `via: n2c`. `cli`: scripts/submit-manifest.sh
#                  (cardano-cli per transaction), the earlier default. Either way at
#                  most 8 connections to the node.
#   REPLAY_CONNECTIONS [4]  submitting connections for SUBMITTER=txflow (1-7)
#   SKIP_SWEEP=1   leave the funds at the run address
#   DRY_RUN=1      stop after step 4: nothing is submitted; gates, the era guard
#                  and a failed fidelity check are reported, not fatal
#   Quiet-network gate (step 0, before anything is planned; design/design-history.md D26):
#   QUIET_WINDOWS ['']  other load's quiet periods, PERIOD@START-END in UTC (see
#                  scripts/quiet_window.py); John's 4-hourly load on Musashi is
#                  4h@02:05-04:00. The whole run must fit inside one window:
#                  START_DELAY_SLOTS, then the schedule to its last release (the
#                  setup lead, DURATION and the clean-up levels, from a trial plan),
#                  then QUIET_MARGIN [10m] for the last transactions to be included
#   MEMPOOL_MAX_PCT [25]  the node's mempool must be at most this full (one
#                  `txflow mempool` sample); 100 turns the check off, and also
#                  txflow replay's own refusal to start above 90% (--allow-full-mempool),
#                  for a run meant to compete with other load
#   WAIT_FOR_QUIET=1  wait (sleeping, re-checking) instead of refusing
#   Census and report (steps 5 and 8):
#   CENSUS [1]     with SUBMITTER=txflow, sample the mempool every CENSUS_EVERY [30s]
#                  during the replay, counting our transactions and others'
#                  (log/mempool.tsv; one more node connection, so at most 7 replay
#                  connections); CENSUS_SIZES ['']: space-separated sizes in bytes
#                  to count as their own class (John's load: 1300)
#   LATE_MS [10000]  a workload send this much after its scheduled time is late
#   SYSTEM_START [systemStart of the packaged Musashi Shelley genesis]  for slot times
#   The report (report.txt, report-windows.tsv) needs no db-sync; the db-sync
#   comparisons (scripts/onchain-timing.sh, onchain-shape.sh) are optional extras.
#   ALLOW_EPOCH_CROSSING=1  in Conway, allow a run that ends after the current
#                  epoch (see the era guard in step 1; Musashi hard-forks to Dijkstra
#                  at an epoch boundary after the 2026-12-04 respin)
#   ALLOW_PPARAMS_DRIFT=1  submit even if the node's protocol parameters differ
#                  from the packaged snapshot (data/musashi-pparams.json) in one
#                  that tx-mimic's planner has built in (fees, sizes, execution
#                  limits and prices, the Plutus V3 cost model; see step 1). Any
#                  other difference is reported, not fatal: refresh the snapshot.
#   ALLOW_FIDELITY_FAIL=1  submit even if the fidelity check fails. Its bounds do
#                  not widen for small samples, so test batches of a few hundred
#                  transactions usually fail it (300 over 10 min: size KS 0.106 > 0.10).
#
# Steps and their scripts:
#   1. context      scripts/musashi-context.sh (era, tip, pparams, wallet UTxOs);
#                   compare the node's protocol parameters with the packaged snapshot
#   2. plan         tx-mimic plan, with --start-hour-utc set to the schedule's start;
#                   in Conway, refuse a run that would cross the epoch boundary
#   3. materialise  txflow materialise
#   4. check        tx-mimic check --manifest (exit if fidelity fails), fee guard
#   5. submit       scripts/submit-manifest.sh, or txflow fund + replay
#   6. inclusion    scripts/check-inclusion.sh, repeated until every accepted
#                   transaction is on chain (or SETTLE_TRIES [6] checks, 2 min apart)
#   7. sweep        scripts/sweep-run.sh, then scripts/stranded-fuel.sh (burner fuel
#                   left unspent, which the sweep cannot recover)
#   8. summary      RUN_DIR/summary.txt, the facts the journal entry needs, and
#                   RUN_DIR/report.txt from scripts/run_report.py (no db-sync)
#
# This spends tADA from KEYS_DIR/musashi-payment.skey.
#
# No shebang: this container has no /usr/bin/env; invoke with `bash`.

set -euo pipefail

# The whole body is a function, so bash parses the file before running any of it:
# editing the script during a run cannot change the run (design/lessons-learned.md).
main() {

if [[ $# -lt 1 || "$1" == -* ]]; then
  echo "usage: bash $0 NAME [extra tx-mimic plan options ...]" >&2
  exit 2
fi
NAME="$1"; shift
EXTRA=("$@")
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(cd "${TX_MIMIC_WORK:-$REPO_ROOT}" && pwd)"
cd "$WORK"
# A file of the install root, relative when the install root is the working
# directory (so a checkout's recorded commands stay as they were).
installed() { if [[ "$WORK" == "$REPO_ROOT" ]]; then echo "$1"; else echo "$REPO_ROOT/$1"; fi; }
# Inside a git checkout (where run keys must be git-ignored and the binaries
# are built with cargo), or a package.
CHECKOUT=0
[[ -f "$REPO_ROOT/Cargo.toml" ]] && git -C "$REPO_ROOT" rev-parse --is-inside-work-tree > /dev/null 2>&1 && CHECKOUT=1

COUNT="${COUNT:-10000}"
DURATION="${DURATION:-1h}"
LAG="${LAG:-300s}"
SEED="${SEED:-$(date +%s)}"
START_DELAY_SLOTS="${START_DELAY_SLOTS:-300}"
MAX_FEES_TADA="${MAX_FEES_TADA:-9000}"
WORKLOAD="${WORKLOAD:-mainnet}"
case "$WORKLOAD" in
  mainnet) workload_dir=data/poc ;;
  plutus-linear | plutus-squared) workload_dir="data/$WORKLOAD" ;;
  *) echo "WORKLOAD is mainnet, plutus-linear or plutus-squared" >&2; exit 2 ;;
esac
SHAPE="${SHAPE:-$(installed "$workload_dir/tx_shape.tsv.gz")}"
TIMING="${TIMING:-$(installed "$workload_dir/timing.yaml")}"
export KEYS_DIR="${KEYS_DIR:-$WORK/keys}"
TXFLOW="${TXFLOW:-}"
SETTLE_TRIES="${SETTLE_TRIES:-6}"
SUBMITTER="${SUBMITTER:-txflow}"
REPLAY_CONNECTIONS="${REPLAY_CONNECTIONS:-4}"
[[ "$SUBMITTER" == cli || "$SUBMITTER" == txflow ]] || { echo "SUBMITTER is cli or txflow" >&2; exit 2; }
MAGIC="${MAGIC:-164}"
QUIET_WINDOWS="${QUIET_WINDOWS:-}"
QUIET_MARGIN="${QUIET_MARGIN:-10m}"
MEMPOOL_MAX_PCT="${MEMPOOL_MAX_PCT:-25}"
CENSUS="${CENSUS:-1}"
CENSUS_EVERY="${CENSUS_EVERY:-30s}"
CENSUS_SIZES="${CENSUS_SIZES:-}"
LATE_MS="${LATE_MS:-10000}"
SYSTEM_START="${SYSTEM_START:-$(jq -r .systemStart "$(installed nix/musashi/shelley-genesis.json)" 2>/dev/null || true)}"
[[ "$SYSTEM_START" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] || { echo "no SYSTEM_START (Shelley genesis systemStart); set it" >&2; exit 2; }
export SYSTEM_START   # musashi-context.sh starts the schedule from the wall-clock slot
if [[ "$SUBMITTER" == txflow && "$CENSUS" == 1 ]] && (( REPLAY_CONNECTIONS + 1 > 8 )); then
  echo "REPLAY_CONNECTIONS=$REPLAY_CONNECTIONS plus the census exceeds 8 node connections; lower it or set CENSUS=0" >&2; exit 2
fi
export CARDANO_NODE_SOCKET_PATH="${CARDANO_NODE_SOCKET_PATH:-$WORK/musashi.socket}"
RUN_DIR="runs/$(date +%Y-%m-%d)-$NAME"
EXPERIMENT="tx-mimic-$NAME"

say() { echo "== $(date -u +%H:%M:%SZ) $*" >&2; }

# txflow fund, then replay (events and outcomes in RUN_DIR/log), then
# log/submissions.tsv in submit-manifest.sh's format from the outcomes, so
# that the inclusion check, the summary and scripts/onchain-timing.sh work
# unchanged. Prints the "schedule started at" line onchain-timing.sh reads.
submit_with_txflow() {
  local log="$RUN_DIR/log" common
  mkdir -p "$log"
  common=(--manifest "$RUN_DIR/manifest.json" --context "$RUN_DIR/musashi-context.yaml" --socket "$CARDANO_NODE_SOCKET_PATH")
  say "fund (txflow)"
  "$TXFLOW" fund "$RUN_DIR/plan.yaml" "${common[@]}" --events "$log/fund-events.jsonl"
  local census_pid=""
  if [[ "$CENSUS" == 1 ]]; then
    local sizes=() s
    for s in $CENSUS_SIZES; do sizes+=(--size "$s"); done
    "$TXFLOW" mempool --socket "$CARDANO_NODE_SOCKET_PATH" --magic "$MAGIC" --manifest "$RUN_DIR/manifest.json" \
      "${sizes[@]}" --every "$CENSUS_EVERY" --for 24h -o "$log/mempool.tsv" 2> "$log/mempool.err" &
    census_pid=$!
    # shellcheck disable=SC2064  # the pid is fixed now
    trap "kill $census_pid 2> /dev/null || true" EXIT
  fi
  say "replay (txflow, $REPLAY_CONNECTIONS connections${census_pid:+, mempool census every $CENSUS_EVERY})"
  local rc=0 full=()
  (( MEMPOOL_MAX_PCT >= 100 )) && full=(--allow-full-mempool)
  "$TXFLOW" replay "$RUN_DIR/plan.yaml" "${common[@]}" "${full[@]}" --connections "$REPLAY_CONNECTIONS" \
    --retry-missing-inputs 15m --events "$log/events.jsonl" --results "$log/results.json" || rc=$?
  if [[ -n "$census_pid" ]]; then kill "$census_pid" 2> /dev/null || true; wait "$census_pid" 2> /dev/null || true; trap - EXIT; fi
  jq -r 'select(.event == "start") | "schedule started at \(.utc) (tip slot \(.tip_slot))"' "$log/events.jsonl" >&2
  {
    printf 'name\ttx_id\tscheduled_ms\tfirst_ms\tlast_ms\tattempts\tresult\n'
    jq -r 'select(.event == "outcome") | [.tx, .tx_id, 0, 0, 0, .attempts, (if .outcome == "rejected" then "error: \(.reason)" else "ok" end)] | @tsv' "$log/fund-events.jsonl"
    # A transaction never sent has no first_sent_ms: left empty, so the report
    # counts it as unsent rather than as a send at time 0.
    jq -r '.[] | [.tx, .tx_id, (.at_ms // 0), (.first_sent_ms // ""), (.last_sent_ms // ""), .attempts,
                  (if .outcome == "included" or (.causes | index("accepted")) then "ok"
                   else "error: \(.outcome) \(.causes | join(", ")) \(.reason // "")" end)] | @tsv' "$log/results.json"
  } > "$log/submissions.tsv"
  if (( rc != 0 )); then
    echo "txflow replay failed (exit $rc); see $log/events.jsonl. Funds are still at the run address:" \
      "recover them with sweep-run $RUN_DIR (scripts/sweep-run.sh), and count unrecoverable burner fuel" \
      "with stranded-fuel $RUN_DIR (scripts/stranded-fuel.sh)" >&2
    exit "$rc"
  fi
}

# 0b. Quiet-network gate: the whole run inside a quiet window of other load, and
# an emptyish mempool, before anything is planned (D26). Waits or refuses; a
# dry run only reports what it would do.
quiet_gate() {
  local needed now verdict line fill inwin
  # refuse MESSAGE: stop, or in a dry run say what would have stopped the run.
  refuse() {
    if [[ "${DRY_RUN:-0}" == 1 ]]; then say "dry run, gate would refuse: $1"; return 0; fi
    echo "$1" >&2; exit 1
  }
  # The schedule's real length (setup lead, workload, clean-up levels) comes
  # from a trial plan; planning takes well under a second.
  [[ -n "$QUIET_WINDOWS" ]] && needed=$(( START_DELAY_SLOTS + $(schedule_span_s) + $(dur_s "$QUIET_MARGIN") ))
  while :; do
    inwin=""
    if [[ -n "$QUIET_WINDOWS" ]]; then
      inwin=", inside a quiet window"
      now="$(date -u +%s)"
      verdict="$(python3 -I "$REPO_ROOT/scripts/quiet_window.py" "$QUIET_WINDOWS" "$now" "$needed")" || true
      case "$verdict" in
        fits) ;;
        never) refuse "no window in QUIET_WINDOWS=$QUIET_WINDOWS holds this run ($needed s); shorten it or clear QUIET_WINDOWS"; inwin="" ;;
        wait\ *)
          read -r _ secs at <<< "$verdict"
          if [[ "${WAIT_FOR_QUIET:-0}" != 1 || "${DRY_RUN:-0}" == 1 ]]; then
            refuse "the run ($(( needed / 60 )) min with margins) does not fit the current quiet window (QUIET_WINDOWS=$QUIET_WINDOWS); it can start at $at. Set WAIT_FOR_QUIET=1 to wait, or QUIET_WINDOWS= to ignore"
            inwin=""
          else
            say "waiting until $at for a quiet window that holds the whole run ($(( needed / 60 )) min)"
            sleep "$secs"; continue
          fi ;;
        *) echo "quiet_window.py: unexpected '$verdict'" >&2; exit 1 ;;
      esac
    fi
    if (( MEMPOOL_MAX_PCT < 100 )); then
      line="$("$TXFLOW" mempool --socket "$CARDANO_NODE_SOCKET_PATH" --magic "$MAGIC" 2> /dev/null | awk -F'\t' 'NR == 2')" || true
      [[ -n "$line" ]] || { echo "could not sample the mempool (txflow mempool); MEMPOOL_MAX_PCT=100 skips the check" >&2; exit 1; }
      fill="$(awk -F'\t' '{ printf "%d", 100 * $3 / $2 }' <<< "$line")"
      if (( fill > MEMPOOL_MAX_PCT )); then
        if [[ "${WAIT_FOR_QUIET:-0}" != 1 || "${DRY_RUN:-0}" == 1 ]]; then
          refuse "the node's mempool is $fill% full (MEMPOOL_MAX_PCT=$MEMPOOL_MAX_PCT); set WAIT_FOR_QUIET=1 to wait"
          break
        fi
        say "mempool $fill% full (> $MEMPOOL_MAX_PCT%); checking again in 60 s"
        sleep 60; continue
      fi
      say "mempool $fill% full$inwin: go"
    fi
    break
  done
}
# Whole seconds in a duration of tx-mimic's forms: an integer with an optional
# unit ms, s, m, h or d (default seconds).
dur_s() {
  local v="$1"
  [[ "$v" =~ ^([0-9]+)(ms|s|m|h|d)?$ ]] || { echo "bad duration '$v' (examples: 3600, 90m, 1h, 500ms)" >&2; exit 2; }
  local n=$(( 10#${BASH_REMATCH[1]} ))
  case "${BASH_REMATCH[2]}" in
    ms) echo $(( (n + 999) / 1000 )) ;; m) echo $(( n * 60 )) ;; h) echo $(( n * 3600 )) ;; d) echo $(( n * 86400 )) ;; *) echo "$n" ;;
  esac
}
# Seconds from the schedule's start to its last release, rounded up: from the
# plan report's schedule_end_ms (PLAN_REPORT), or from a trial plan with this
# run's inputs and a start hour of now plus the start delay.
schedule_span_s() {
  local report="${1:-}" tmp="" hour
  if [[ -z "$report" ]]; then
    tmp="$(mktemp -d)"
    hour="$(date -u -d "@$(( $(date -u +%s) + START_DELAY_SLOTS ))" +'%H %M' | awk '{printf "%.4f", $1 + $2 / 60}')"
    "$TX_MIMIC" plan --shape "$SHAPE" --timing "$TIMING" --count "$COUNT" --duration "$DURATION" --seed "$SEED" \
      --lag "$LAG" --start-hour-utc "$hour" "${EXTRA[@]}" --out "$tmp/plan.yaml" > /dev/null 2> "$tmp/err" ||
      { echo "trial plan for the quiet-window gate failed:" >&2; cat "$tmp/err" >&2; rm -rf "$tmp"; exit 1; }
    report="$tmp/plan.report.yaml"
  fi
  local ms; ms="$(awk '/^ *schedule_end_ms:/ { print $2 }' "$report")"
  [[ -n "$tmp" ]] && rm -rf "$tmp"
  [[ "$ms" =~ ^[0-9]+$ ]] || { echo "no schedule_end_ms in the plan report (tx-mimic too old?)" >&2; exit 1; }
  echo $(( (ms + 999) / 1000 ))
}

# 0. Preflight: tools, socket, keys, a fresh run directory.
tools=(cardano-cli jq awk python3)
(( CHECKOUT )) && tools+=(cargo git)
[[ "$SUBMITTER" == cli ]] && tools+=(yq flock)
for d in "$DURATION" "$LAG" "$QUIET_MARGIN"; do dur_s "$d" > /dev/null; done   # exits on a bad duration
for tool in "${tools[@]}"; do
  command -v "$tool" > /dev/null || { echo "$tool not on PATH (run inside nix develop)" >&2; exit 1; }
done
[[ -S "$CARDANO_NODE_SOCKET_PATH" ]] || { echo "no node socket at $CARDANO_NODE_SOCKET_PATH" >&2; exit 1; }
[[ -f "$KEYS_DIR/musashi-payment.skey" && -f "$KEYS_DIR/musashi-payment.address" ]] || { echo "missing $KEYS_DIR/musashi-payment.{skey,address}" >&2; exit 1; }
[[ ! -e "$RUN_DIR" ]] || { echo "$RUN_DIR exists; pick another NAME" >&2; exit 1; }
# In a checkout, the run key written into RUN_DIR must never be committable.
if (( CHECKOUT )); then
  git check-ignore -q "$RUN_DIR/run.skey" || { echo "$RUN_DIR is not git-ignored; refusing" >&2; exit 1; }
fi

if [[ -z "${TX_MIMIC:-}" ]]; then
  (( CHECKOUT )) || { echo "TX_MIMIC is not set and this is not a checkout to build it in" >&2; exit 1; }
  say "building tx-mimic"
  cargo build --release --quiet -p tx-mimic || { echo "tx-mimic did not build" >&2; exit 1; }
  TX_MIMIC="${CARGO_TARGET_DIR:-$REPO_ROOT/target}/release/tx-mimic"
fi
if [[ -z "$TXFLOW" ]]; then
  (( CHECKOUT )) || { echo "TXFLOW is not set and this is not a checkout to build it in" >&2; exit 1; }
  TXFLOW="$(bash "$REPO_ROOT/scripts/txflow.sh")" || { echo "txflow did not build (scripts/txflow.sh)" >&2; exit 1; }
fi
"$TXFLOW" --help > /dev/null 2>&1 || { echo "$TXFLOW does not run" >&2; exit 1; }
if [[ "$SUBMITTER" == txflow ]] && ! "$TXFLOW" replay --help > /dev/null 2>&1; then
  echo "$TXFLOW has no replay command: it needs txflow 0.4.0 or later (nix/txflow.json)" >&2
  exit 1
fi
quiet_gate
mkdir -p "$RUN_DIR"
exec > >(tee -a "$RUN_DIR/run-batch.log") 2>&1

# 1. Context. The schedule starts START_DELAY_SLOTS (1-second slots) after the
# later of the tip and the wall-clock slot; t_start is that slot's time.
say "context ($RUN_DIR)"
bash "$REPO_ROOT/scripts/musashi-context.sh" "$RUN_DIR" "$START_DELAY_SLOTS"
start_slot="$(sed -n 's/^slots: { start: \([0-9]*\),.*/\1/p' "$RUN_DIR/musashi-context.yaml")"
[[ "$start_slot" =~ ^[0-9]+$ ]] || { echo "no start slot in $RUN_DIR/musashi-context.yaml" >&2; exit 1; }
t_start=$(( $(date -u -d "$SYSTEM_START" +%s) + start_slot ))
START_HOUR="$(date -u -d "@$t_start" +'%H %M' | awk '{printf "%.4f", $1 + $2 / 60}')"
(( $(date -u +%s) + 60 < t_start )) || { echo "the wallet query ate the start delay; raise START_DELAY_SLOTS" >&2; exit 1; }

ERA="$(sed -n 's/^era: //p' "$RUN_DIR/musashi-context.yaml")"
say "era $ERA"

# Protocol parameters. The run always uses the node's (the context step queried
# them), but the planner has some built in (PlanConfig::default and
# MUSASHI_BURNER in crates/tx-mimic/src/plan.rs), and the snapshot in
# data/musashi-pparams.json serves the offline checks and the Plutus-weighted
# workloads (D29). A change to one the planner relies on makes its fee, size and
# execution estimates wrong; any other change only makes the snapshot stale.
PPARAMS_SNAPSHOT="$(installed data/musashi-pparams.json)"
PLANNER_PPARAMS='["txFeePerByte","txFeeFixed","maxTxSize","maxValueSize","utxoCostPerByte",
  "collateralPercentage","executionUnitPrices","maxTxExecutionUnits","minFeeRefScriptCostPerByte",
  "maxRefScriptSizePerTx","refScriptCostStride","refScriptCostMultiplier"]'
pparams_diff() {  # KEYS (a jq array, or null for all): keys whose values differ
  jq -r --slurpfile live "$RUN_DIR/musashi-pparams.json" --argjson keys "$1" '
    . as $snap | $live[0] as $live
    | (if $keys == null then ($snap + $live | keys) else $keys end)
    | map(select($snap[.] != $live[.])) | join(", ")' "$PPARAMS_SNAPSHOT"
}
planner_drift="$(pparams_diff "$PLANNER_PPARAMS")"
cm_live="$(jq -c '.costModels.PlutusV3' "$RUN_DIR/musashi-pparams.json")"
[[ "$cm_live" == "$(jq -c '.costModels.PlutusV3' "$PPARAMS_SNAPSHOT")" ]] ||
  planner_drift="${planner_drift:+$planner_drift, }costModels.PlutusV3"
other_drift="$(pparams_diff null)"
if [[ -n "$other_drift" ]]; then
  say "protocol parameters differ from the packaged snapshot: $other_drift. The run uses the node's; refresh the snapshot (cardano-cli dijkstra query protocol-parameters --testnet-magic $MAGIC --out-file data/musashi-pparams.json) and commit it"
fi
if [[ -n "$planner_drift" ]]; then
  msg="the planner's built-in protocol parameters are out of date ($planner_drift changed): its fee, size and execution estimates are wrong; update PlanConfig::default and MUSASHI_BURNER in crates/tx-mimic/src/plan.rs, or set ALLOW_PPARAMS_DRIFT=1"
  if [[ "${DRY_RUN:-0}" == 1 ]]; then say "dry run, protocol-parameter check would refuse: $msg"
  elif [[ "${ALLOW_PPARAMS_DRIFT:-0}" == 1 ]]; then say "$msg; continuing anyway (ALLOW_PPARAMS_DRIFT=1)"
  else echo "$msg" >&2; exit 1; fi
fi

# 2. Plan.
say "plan: $COUNT transactions over $DURATION, seed $SEED, lag $LAG, start hour $START_HOUR UTC"
INPUTS=(--shape "$SHAPE" --timing "$TIMING" --count "$COUNT" --duration "$DURATION" --seed "$SEED" --lag "$LAG" --start-hour-utc "$START_HOUR" "${EXTRA[@]}")
# The transport is a plan option only (`tx-mimic check` does not take it).
PLAN_ONLY=()
[[ "$SUBMITTER" == txflow ]] && PLAN_ONLY=(--via n2c)
"$TX_MIMIC" plan "${INPUTS[@]}" "${PLAN_ONLY[@]}" --experiment "$EXPERIMENT" --out "$RUN_DIR/plan.yaml"

# Era guard. In Conway txflow encodes Conway transactions, which a Dijkstra
# node rejects, and a hard fork takes effect only at an epoch boundary; so in
# Conway the whole schedule (to its last release, from the plan) and
# QUIET_MARGIN must end before the current epoch does, unless
# ALLOW_EPOCH_CROSSING=1 (when no hard fork is due at that boundary).
epoch_end_slot="$(sed -n 's/^# epoch_end_slot: //p' "$RUN_DIR/musashi-context.yaml")"
if [[ "$ERA" == conway && "${ALLOW_EPOCH_CROSSING:-0}" != 1 ]]; then
  run_end_slot=$(( start_slot + $(schedule_span_s "$RUN_DIR/plan.report.yaml") + $(dur_s "$QUIET_MARGIN") ))
  if (( run_end_slot > epoch_end_slot )); then
    msg="the network is in Conway and this run would end $(( (run_end_slot - epoch_end_slot) / 60 )) min after the epoch does ($(date -u -d "@$(( $(date -u -d "$SYSTEM_START" +%s) + epoch_end_slot ))" +%H:%MZ)), where a hard fork to Dijkstra may take effect; shorten it, wait for the next epoch, or set ALLOW_EPOCH_CROSSING=1"
    if [[ "${DRY_RUN:-0}" == 1 ]]; then say "dry run, era guard would refuse: $msg"; else echo "$msg" >&2; exit 1; fi
  fi
fi

# 3. Materialise (the context names its pparams file relative to itself).
say "materialise"
(cd "$RUN_DIR" && "$TXFLOW" materialise --context musashi-context.yaml -o manifest.json plan.yaml)

# 4. Fidelity of the built transactions, and the fee guard.
say "fidelity check against the manifest"
if ! "$TX_MIMIC" check "${INPUTS[@]}" --manifest "$RUN_DIR/manifest.json" --report "$RUN_DIR/fidelity.yaml"; then
  if [[ "${DRY_RUN:-0}" == 1 ]]; then
    say "dry run, fidelity fails (see $RUN_DIR/fidelity.yaml); a real run would need ALLOW_FIDELITY_FAIL=1"
  else
    [[ "${ALLOW_FIDELITY_FAIL:-0}" == 1 ]] || { echo "fidelity fails (see $RUN_DIR/fidelity.yaml); ALLOW_FIDELITY_FAIL=1 submits anyway" >&2; exit 1; }
    say "fidelity fails; continuing anyway (ALLOW_FIDELITY_FAIL=1)"
  fi
fi
FEES="$(jq '[.txs[].fee] | add' "$RUN_DIR/manifest.json")"
N_TXS="$(jq '.txs | length' "$RUN_DIR/manifest.json")"
awk -v f="$FEES" -v m="$MAX_FEES_TADA" 'BEGIN { exit !(f / 1e6 < m) }' || {
  echo "manifest fees $((FEES / 1000000)) tADA reach MAX_FEES_TADA=$MAX_FEES_TADA; not submitting" >&2; exit 1; }
FUEL="$(awk '/^ *burner_fuel_lovelace:/ { print $2 }' "$RUN_DIR/plan.report.yaml")"
fuel_note=""
(( ${FUEL:-0} > 0 )) && fuel_note=", plus $((FUEL / 1000000)) tADA of burner fuel (recovered as each script transaction runs; stranded for any that never does)"
say "$N_TXS transactions, fees $((FEES / 1000000)) tADA$fuel_note; schedule starts at $(date -u -d "@$t_start" +%H:%M:%SZ)"

[[ "${DRY_RUN:-0}" == 1 ]] && { say "dry run: stopping before submission"; exit 0; }

# 5. Submit.
if [[ "$SUBMITTER" == txflow ]]; then
  submit_with_txflow
else
  bash "$REPO_ROOT/scripts/submit-manifest.sh" "$RUN_DIR/plan.yaml" "$RUN_DIR/manifest.json" "$RUN_DIR/log"
fi

# 6. Inclusion, until every accepted transaction is on chain.
missing=-1
for (( try = 1; try <= SETTLE_TRIES; try++ )); do
  say "inclusion check $try of $SETTLE_TRIES"
  bash "$REPO_ROOT/scripts/check-inclusion.sh" "$RUN_DIR/manifest.json" "$RUN_DIR/log" | tee "$RUN_DIR/inclusion.txt"
  missing="$(awk -F': *' '/^accepted but not on chain/ { print $2 }' "$RUN_DIR/inclusion.txt")"
  [[ "$missing" == 0 ]] && break
  (( try < SETTLE_TRIES )) && sleep 120
done

# 7. Sweep, once nothing more of the run can land (a late clean-up would race the sweep).
if [[ "${SKIP_SWEEP:-0}" == 1 ]]; then
  say "sweep skipped (SKIP_SWEEP=1)"
elif [[ "$missing" != 0 ]]; then
  say "sweep skipped: $missing accepted transactions are not on chain yet; run sweep-run.sh $RUN_DIR later"
else
  say "sweep"
  bash "$REPO_ROOT/scripts/sweep-run.sh" "$RUN_DIR"
fi
if (( ${FUEL:-0} > 0 )); then
  say "burner fuel left unspent"
  bash "$REPO_ROOT/scripts/stranded-fuel.sh" "$RUN_DIR" > "$RUN_DIR/stranded-fuel.txt" || echo "stranded:   not checked (scripts/stranded-fuel.sh failed)" > "$RUN_DIR/stranded-fuel.txt"
fi

# 8. Summary.
{
  echo "run:        $RUN_DIR  (experiment $EXPERIMENT)"
  echo "plan:       tx-mimic plan ${INPUTS[*]}"
  echo "manifest:   $N_TXS transactions; $(jq -r '[.txs[] | .kind] | group_by(.) | map("\(.[0]) \(length)") | join(", ")' "$RUN_DIR/manifest.json")"
  if [[ -f "$RUN_DIR/fidelity.yaml" ]]; then
    echo "fidelity:   $(grep -m1 -E '^ *verdict:' "$RUN_DIR/fidelity.yaml" | sed 's/^ *//') (details in fidelity.yaml)"
  else
    echo "fidelity:   no report (tx-mimic check stopped with an error; see the batch log)"
  fi
  echo "fees:       $(awk -v f="$FEES" 'BEGIN { printf "%.6f", f / 1e6 }') tADA (manifest)"
  awk -F'\t' 'NR > 1 { n++; r[$7 ~ /^ok/ ? "accepted" : "rejected"]++; if ($6 > 1) re++ }
              NR > 1 && $1 ~ /^t/ && $4 != "" && $4 != 0 { d[++w] = $4 - $3 }
              NR > 1 && $1 ~ /^t/ && ($4 == "" || $4 == 0) { u++ }
              END { asort(d); printf "submitted:  %d; accepted %d, rejected %d, retried %d; workload start lag p50 %d ms, p99 %d ms, max %d ms%s\n",
                    n, r["accepted"], r["rejected"], re, d[int((w - 1) * .5) + 1], d[int((w - 1) * .99) + 1], d[w], (u ? sprintf("; %d workload never sent", u) : "") }' "$RUN_DIR/log/submissions.tsv"
  echo "inclusion:  $(head -1 "$RUN_DIR/inclusion.txt"); accepted but not on chain: $missing"
  python3 -I "$REPO_ROOT/scripts/run_report.py" "$RUN_DIR" "$SYSTEM_START" --late-ms "$LATE_MS" --summary || echo "report:     failed (scripts/run_report.py)"
  [[ -f "$RUN_DIR/stranded-fuel.txt" ]] && cat "$RUN_DIR/stranded-fuel.txt"
  if [[ -f "$RUN_DIR/sweep/sweep.tsv" ]]; then
    sweep_fees=0
    for f in "$RUN_DIR"/sweep/*.signed; do
      sweep_fees=$(( sweep_fees + $(cardano-cli debug transaction view --tx-file "$f" | jq -r .fee | cut -d' ' -f1) ))
    done
    awk -F'\t' -v sf="$sweep_fees" '{ n++; u += $3; l += $4 } END {
      printf "swept:      %d UTxOs, %.6f tADA to the wallet (%.6f after %d sweep fees of %.6f tADA)\n", u, l / 1e6, (l - sf) / 1e6, n, sf / 1e6 }' "$RUN_DIR/sweep/sweep.tsv"
  else
    echo "swept:      no"
  fi
} | tee "$RUN_DIR/summary.txt" >&2
python3 -I "$REPO_ROOT/scripts/run_report.py" "$RUN_DIR" "$SYSTEM_START" --late-ms "$LATE_MS" > /dev/null \
  && say "report: $RUN_DIR/report.txt (by 5-minute window: $RUN_DIR/report-windows.tsv)"
say "done"
}

main "$@"
exit
