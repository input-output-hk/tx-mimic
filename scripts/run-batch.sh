# shellcheck shell=bash
# One batch on Musashi, end to end: plan, materialise, fidelity check, submit,
# wait for inclusion, sweep the run address back to the wallet, summarize.
#
# Usage (from the repository root, inside `nix develop`, with a node socket):
#   bash scripts/run-batch.sh NAME [extra txgen plan options ...]
#
# NAME becomes the run directory runs/YYYY-MM-DD-NAME (the local date; it must not
# exist yet) and the txflow experiment leios-txgen-NAME. Extra arguments are
# passed to `txgen plan` and `txgen check` (for example --no-cleanup or --max-depth 30).
#
# Environment (defaults in brackets):
#   COUNT [10000]  DURATION [1h]  LAG [300s]  workload size, length and output lag
#   SEED [seconds since the epoch at start]
#   START_DELAY_SLOTS [300]  slots between the context's tip and the schedule's start;
#                  it must cover the wallet query (about 2 min), plan and materialise
#   MAX_FEES_TADA [9000]  abort before submitting if the manifest's fees reach this
#                  (AGENTS.md: runs under 10,000 tADA unrecovered need no extra approval)
#   SHAPE [data/poc/tx_shape.tsv.gz]  TIMING [data/poc/timing.yaml]
#   TXFLOW [vendor/txflow/target/release/txflow]  built with cargo if it does not run
#   CABAL_BUILDDIR  cabal --builddir for txgen; set it (e.g. dist-host) when
#                  running outside the agent container, so the two sides do not share
#                  dist-newstyle (its paths are absolute; AGENTS.md, container limits 4)
#   CARDANO_NODE_SOCKET_PATH [./musashi.socket]
#   SUBMITTER [cli]  `cli`: scripts/submit-manifest.sh (cardano-cli per transaction);
#                  `txflow`: `txflow fund` and `txflow replay` over N2C (D23), which
#                  needs a txflow built with patches/txflow/0002; the plan's releases
#                  are then `via: n2c`. Either way at most 8 connections to the node.
#   REPLAY_CONNECTIONS [4]  submitting connections for SUBMITTER=txflow (1-7)
#   SKIP_SWEEP=1   leave the funds at the run address
#   DRY_RUN=1      stop after step 4: nothing is submitted
#   ALLOW_FIDELITY_FAIL=1  submit even if the fidelity check fails. Its bounds do
#                  not widen for small samples, so test batches of a few hundred
#                  transactions usually fail it (300 over 10 min: size KS 0.106 > 0.10).
#
# Steps and their scripts:
#   1. context      scripts/musashi-context.sh (tip, pparams, wallet UTxOs)
#   2. plan         txgen plan, with --start-hour-utc set to the schedule's start
#   3. materialise  txflow materialise
#   4. check        txgen check --manifest (exit if fidelity fails), fee guard
#   5. submit       scripts/submit-manifest.sh, or txflow fund + replay
#   6. inclusion    scripts/check-inclusion.sh, repeated until every accepted
#                   transaction is on chain (or SETTLE_TRIES [6] checks, 2 min apart)
#   7. sweep        scripts/sweep-run.sh
#   8. summary      RUN_DIR/summary.txt, the facts the journal entry needs
#
# This spends tADA from keys/musashi-payment.skey.
#
# No shebang: this container has no /usr/bin/env; invoke with `bash`.

set -euo pipefail

# The whole body is a function, so bash parses the file before running any of it:
# editing the script during a run cannot change the run (lessons-learned.md).
main() {

if [[ $# -lt 1 || "$1" == -* ]]; then
  echo "usage: bash $0 NAME [extra txgen plan options ...]" >&2
  exit 2
fi
NAME="$1"; shift
EXTRA=("$@")
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

COUNT="${COUNT:-10000}"
DURATION="${DURATION:-1h}"
LAG="${LAG:-300s}"
SEED="${SEED:-$(date +%s)}"
START_DELAY_SLOTS="${START_DELAY_SLOTS:-300}"
MAX_FEES_TADA="${MAX_FEES_TADA:-9000}"
SHAPE="${SHAPE:-data/poc/tx_shape.tsv.gz}"
TIMING="${TIMING:-data/poc/timing.yaml}"
TXFLOW="${TXFLOW:-$REPO_ROOT/vendor/txflow/target/release/txflow}"
SETTLE_TRIES="${SETTLE_TRIES:-6}"
SUBMITTER="${SUBMITTER:-cli}"
REPLAY_CONNECTIONS="${REPLAY_CONNECTIONS:-4}"
[[ "$SUBMITTER" == cli || "$SUBMITTER" == txflow ]] || { echo "SUBMITTER is cli or txflow" >&2; exit 2; }
export CARDANO_NODE_SOCKET_PATH="${CARDANO_NODE_SOCKET_PATH:-$REPO_ROOT/musashi.socket}"
RUN_DIR="runs/$(date +%Y-%m-%d)-$NAME"
EXPERIMENT="leios-txgen-$NAME"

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
  say "replay (txflow, $REPLAY_CONNECTIONS connections)"
  local rc=0
  "$TXFLOW" replay "$RUN_DIR/plan.yaml" "${common[@]}" --connections "$REPLAY_CONNECTIONS" \
    --retry-missing-inputs 15m --events "$log/events.jsonl" --results "$log/results.json" || rc=$?
  jq -r 'select(.event == "start") | "schedule started at \(.utc) (tip slot \(.tip_slot))"' "$log/events.jsonl" >&2
  {
    printf 'name\ttx_id\tscheduled_ms\tfirst_ms\tlast_ms\tattempts\tresult\n'
    jq -r 'select(.event == "outcome") | [.tx, .tx_id, 0, 0, 0, .attempts, (if .outcome == "rejected" then "error: \(.reason)" else "ok" end)] | @tsv' "$log/fund-events.jsonl"
    jq -r '.[] | [.tx, .tx_id, (.at_ms // 0), (.first_sent_ms // 0), (.last_sent_ms // 0), .attempts,
                  (if .outcome == "included" or (.causes | index("accepted")) then "ok"
                   else "error: \(.outcome) \(.causes | join(", ")) \(.reason // "")" end)] | @tsv' "$log/results.json"
  } > "$log/submissions.tsv"
  (( rc == 0 )) || { echo "txflow replay failed (exit $rc); see $log/events.jsonl" >&2; exit "$rc"; }
}

# 0. Preflight: tools, socket, keys, a fresh run directory.
for tool in cardano-cli jq cabal git awk; do
  command -v "$tool" > /dev/null || { echo "$tool not on PATH (run inside nix develop)" >&2; exit 1; }
done
[[ -S "$CARDANO_NODE_SOCKET_PATH" ]] || { echo "no node socket at $CARDANO_NODE_SOCKET_PATH" >&2; exit 1; }
[[ -f keys/musashi-payment.skey && -f keys/musashi-payment.address ]] || { echo "missing keys/musashi-payment.{skey,address}" >&2; exit 1; }
[[ ! -e "$RUN_DIR" ]] || { echo "$RUN_DIR exists; pick another NAME" >&2; exit 1; }
git check-ignore -q "$RUN_DIR/run.skey" || { echo "$RUN_DIR is not git-ignored; refusing" >&2; exit 1; }

say "building txgen"
builddir=()
[[ -n "${CABAL_BUILDDIR:-}" ]] && builddir=(--builddir "$CABAL_BUILDDIR")
cabal build -v0 "${builddir[@]}" exe:txgen || {
  echo "txgen did not build. First run on this machine? Run 'cabal update' once (the index is per user)," >&2
  echo "and outside the agent container set CABAL_BUILDDIR=dist-host." >&2
  exit 1; }
TXGEN="$(cabal list-bin -v0 "${builddir[@]}" exe:txgen)"
if ! "$TXFLOW" --help > /dev/null 2>&1; then
  say "building txflow"
  bash scripts/apply-txflow-patches.sh
  cargo build --release --quiet --manifest-path vendor/txflow/Cargo.toml
  TXFLOW="$REPO_ROOT/vendor/txflow/target/release/txflow"
fi
if [[ "$SUBMITTER" == txflow ]] && ! "$TXFLOW" replay --help > /dev/null 2>&1; then
  echo "$TXFLOW has no replay: run bash scripts/apply-txflow-patches.sh, then" >&2
  echo "cargo build --release --manifest-path vendor/txflow/Cargo.toml" >&2
  exit 1
fi
mkdir -p "$RUN_DIR"
exec > >(tee -a "$RUN_DIR/run-batch.log") 2>&1

# 1. Context. The schedule starts START_DELAY_SLOTS (1-second slots) after the tip it reads.
say "context ($RUN_DIR)"
t_context="$(date -u +%s)"
bash scripts/musashi-context.sh "$RUN_DIR" "$START_DELAY_SLOTS"
t_start=$(( t_context + START_DELAY_SLOTS ))
START_HOUR="$(date -u -d "@$t_start" +'%H %M' | awk '{printf "%.4f", $1 + $2 / 60}')"
(( $(date -u +%s) + 60 < t_start )) || { echo "the wallet query ate the start delay; raise START_DELAY_SLOTS" >&2; exit 1; }

# 2. Plan.
say "plan: $COUNT transactions over $DURATION, seed $SEED, lag $LAG, start hour $START_HOUR UTC"
INPUTS=(--shape "$SHAPE" --timing "$TIMING" --count "$COUNT" --duration "$DURATION" --seed "$SEED" --lag "$LAG" --start-hour-utc "$START_HOUR" "${EXTRA[@]}")
# The transport is a plan option only (`txgen check` does not take it).
PLAN_ONLY=()
[[ "$SUBMITTER" == txflow ]] && PLAN_ONLY=(--via n2c)
"$TXGEN" plan "${INPUTS[@]}" "${PLAN_ONLY[@]}" --experiment "$EXPERIMENT" --out "$RUN_DIR/plan.yaml"

# 3. Materialise (the context names its pparams file relative to itself).
say "materialise"
(cd "$RUN_DIR" && "$TXFLOW" materialise --context musashi-context.yaml -o manifest.json plan.yaml)

# 4. Fidelity of the built transactions, and the fee guard.
say "fidelity check against the manifest"
if ! "$TXGEN" check "${INPUTS[@]}" --manifest "$RUN_DIR/manifest.json" --report "$RUN_DIR/fidelity.yaml"; then
  [[ "${ALLOW_FIDELITY_FAIL:-0}" == 1 ]] || { echo "fidelity fails (see $RUN_DIR/fidelity.yaml); ALLOW_FIDELITY_FAIL=1 submits anyway" >&2; exit 1; }
  say "fidelity fails; submitting anyway (ALLOW_FIDELITY_FAIL=1)"
fi
FEES="$(jq '[.txs[].fee] | add' "$RUN_DIR/manifest.json")"
N_TXS="$(jq '.txs | length' "$RUN_DIR/manifest.json")"
awk -v f="$FEES" -v m="$MAX_FEES_TADA" 'BEGIN { exit !(f / 1e6 < m) }' || {
  echo "manifest fees $((FEES / 1000000)) tADA reach MAX_FEES_TADA=$MAX_FEES_TADA; not submitting" >&2; exit 1; }
say "$N_TXS transactions, fees $((FEES / 1000000)) tADA; schedule starts at $(date -u -d "@$t_start" +%H:%M:%SZ)"

[[ "${DRY_RUN:-0}" == 1 ]] && { say "dry run: stopping before submission"; exit 0; }

# 5. Submit.
if [[ "$SUBMITTER" == txflow ]]; then
  submit_with_txflow
else
  bash scripts/submit-manifest.sh "$RUN_DIR/plan.yaml" "$RUN_DIR/manifest.json" "$RUN_DIR/log"
fi

# 6. Inclusion, until every accepted transaction is on chain.
missing=-1
for (( try = 1; try <= SETTLE_TRIES; try++ )); do
  say "inclusion check $try of $SETTLE_TRIES"
  bash scripts/check-inclusion.sh "$RUN_DIR/manifest.json" "$RUN_DIR/log" | tee "$RUN_DIR/inclusion.txt"
  missing="$(awk -F': *' '/^accepted but not on chain/ { print $2 }' "$RUN_DIR/inclusion.txt")"
  [[ "$missing" == 0 ]] && break
  (( try < SETTLE_TRIES )) && sleep 120
done

# 7. Sweep, once nothing more of the run can land (a late clean-up would race the sweep).
if [[ "${SKIP_SWEEP:-0}" == 1 ]]; then
  say "sweep skipped (SKIP_SWEEP=1)"
elif [[ "$missing" != 0 ]]; then
  say "sweep skipped: $missing accepted transactions are not on chain yet; run scripts/sweep-run.sh $RUN_DIR later"
else
  say "sweep"
  bash scripts/sweep-run.sh "$RUN_DIR"
fi

# 8. Summary.
{
  echo "run:        $RUN_DIR  (experiment $EXPERIMENT)"
  echo "plan:       txgen plan ${INPUTS[*]}"
  echo "manifest:   $N_TXS transactions; $(jq -r '[.txs[] | .kind] | group_by(.) | map("\(.[0]) \(length)") | join(", ")' "$RUN_DIR/manifest.json")"
  echo "fidelity:   $(grep -m1 -E '^ *verdict:' "$RUN_DIR/fidelity.yaml" | sed 's/^ *//') (details in fidelity.yaml)"
  echo "fees:       $(awk -v f="$FEES" 'BEGIN { printf "%.6f", f / 1e6 }') tADA (manifest)"
  awk -F'\t' 'NR > 1 { n++; r[$7 ~ /^ok/ ? "accepted" : "rejected"]++; if ($6 > 1) re++ }
              NR > 1 && $1 ~ /^t/ { d[++w] = $4 - $3 }
              END { asort(d); printf "submitted:  %d; accepted %d, rejected %d, retried %d; workload start lag p50 %d ms, p99 %d ms, max %d ms\n",
                    n, r["accepted"], r["rejected"], re, d[int(w * .5)], d[int(w * .99)], d[w] }' "$RUN_DIR/log/submissions.tsv"
  echo "inclusion:  $(head -1 "$RUN_DIR/inclusion.txt"); accepted but not on chain: $missing"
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
say "done"
}

main "$@"
exit
