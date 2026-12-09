# shellcheck shell=bash
# Submit a materialised txflow manifest to Musashi with cardano-cli, following
# the plan's schedule. The earlier submitter; `txflow replay` replaced it as the default (D23).
#
# Usage (from the repository root, with the forwarded socket in place):
#   bash scripts/submit-manifest.sh PLAN.yaml MANIFEST.json LOG_DIR
#
# 0. Writes every transaction's text envelope (`Tx DijkstraEra` or `Tx ConwayEra`, from the manifest's `tx_format`) to LOG_DIR/tx/
#    in one pass over the manifest.
# 1. Submits the funding transactions (manifest kind `funding`) back to back
#    (each spends the previous one's change, which the mempool already holds),
#    then waits until the last one's first output is on chain.
# 2. Waits until the node's tip reaches the manifest's `slots.start` (validity
#    windows count from it), then takes that moment as time 0.
# 3. Submits every scheduled transaction at time 0 plus its `at` offset (from the
#    plan's schedule) via `cardano-cli ERA transaction submit` (ERA: the manifest's `tx_format`), each in the
#    background, at most CONCURRENCY (default 128, counting transactions that
#    are waiting to retry) at once: one call through the
#    forwarded socket takes about 0.5 s, more than the gap between arrivals in a
#    burst. Every call to the node (submit or query) takes one of NODE_SLOTS
#    slots (default and maximum 8; AGENTS.md), so at most 8 connections to the
#    node are open at once, however many jobs are waiting. Concurrent submissions can reach the node out of order, which is
#    safe for tx-mimic plans: a child is scheduled at least the plan's lag (60 s by
#    default) after its parent.
#
# Retries. A transaction rejected because inputs are missing (BadInputsUTxO, or
# AllInputsAreSpent when all of them are) is resubmitted every RETRY_EVERY_S
# seconds (default 10) for up to RETRY_FOR_S seconds (default 900). Musashi
# accepts a transaction and later takes it out of the mempool well before its
# outputs are spendable at the tip (67 to 169 s seen, 2026-11-23); every
# accepted transaction was eventually included, so a child of an accepted
# parent only has to wait. If AllInputsAreSpent persists, the transaction may
# itself be on chain already, which is checked. Any other rejection is final.
#
# Each transaction gets one line in LOG_DIR/submissions.tsv (lines appended
# atomically, so not in order): name, tx id, scheduled offset, first attempt,
# last attempt (ms from time 0), attempts, and the result (`ok`,
# `ok-on-chain` or `error: …`). A transaction rejected for good is logged and
# the run continues; its descendants will then be rejected too.
#
# This spends tADA from the run key: AGENTS.md § Confidentiality sets who may
# approve a run.
#
# No shebang: this container has no /usr/bin/env; invoke with `bash`.

set -euo pipefail

if [[ $# -lt 3 ]]; then
  echo "usage: bash $0 PLAN.yaml MANIFEST.json LOG_DIR" >&2
  exit 2
fi
PLAN="$1"
MANIFEST="$2"
LOG_DIR="$3"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# The working directory (runs/, keys/, the default node socket): TX_MIMIC_WORK,
# as in run-batch.sh, or the repository root.
WORK="${TX_MIMIC_WORK:-$REPO_ROOT}"
MAGIC="${MAGIC:-164}"
export CARDANO_NODE_SOCKET_PATH="${CARDANO_NODE_SOCKET_PATH:-$WORK/musashi.socket}"
[[ -S "$CARDANO_NODE_SOCKET_PATH" ]] || { echo "no node socket at $CARDANO_NODE_SOCKET_PATH" >&2; exit 1; }
[[ "$(jq -r .network_magic "$MANIFEST")" == "$MAGIC" ]] || { echo "manifest is not for magic $MAGIC" >&2; exit 1; }
# The manifest's encoding (txflow: `conway` or `dijkstra`) picks the envelope
# type and the cardano-cli era; a Conway manifest cannot be submitted after the
# network has hard-forked to Dijkstra.
TX_FORMAT="$(jq -r '.tx_format // "dijkstra"' "$MANIFEST")"
case "$TX_FORMAT" in
  conway) ENVELOPE="Tx ConwayEra" ;;
  dijkstra) ENVELOPE="Tx DijkstraEra" ;;
  *) echo "manifest tx_format $TX_FORMAT is neither conway nor dijkstra" >&2; exit 1 ;;
esac

CONCURRENCY="${CONCURRENCY:-128}"
NODE_SLOTS="${NODE_SLOTS:-8}"
(( NODE_SLOTS >= 1 && NODE_SLOTS <= 8 )) || { echo "NODE_SLOTS must be 1..8 (AGENTS.md: at most 8 connections to a node)" >&2; exit 1; }
RETRY_EVERY_S="${RETRY_EVERY_S:-10}"
RETRY_FOR_S="${RETRY_FOR_S:-900}"
mkdir -p "$LOG_DIR/tx" "$LOG_DIR/slots"
LOG="$LOG_DIR/submissions.tsv"
printf 'name\ttx_id\tscheduled_ms\tfirst_ms\tlast_ms\tattempts\tresult\n' > "$LOG"

# 0. Envelopes and tx ids, in one pass.
jq -r '.txs[] | "\(.name)\t\(.tx_id)\t\(.cbor_hex)"' "$MANIFEST" |
  while IFS=$'\t' read -r name txid cbor; do
    printf '{"type": "%s", "description": "%s", "cborHex": "%s"}\n' "$ENVELOPE" "$name" "$cbor" > "$LOG_DIR/tx/${name//\//_}.json"
    printf '%s\t%s\n' "$name" "$txid"
  done > "$LOG_DIR/txids.tsv"
declare -A TXID
while IFS=$'\t' read -r name txid; do TXID[$name]="$txid"; done < "$LOG_DIR/txids.tsv"
echo "wrote ${#TXID[@]} envelopes" >&2

# cli ARGS: one cardano-cli call, holding one of NODE_SLOTS lock files while it
# runs (flock exits 75 only when the slot is busy), so at most NODE_SLOTS calls
# reach the node at once.
cli() {
  local i rc
  while :; do
    for ((i = 0; i < NODE_SLOTS; i++)); do
      if flock -n -E 75 "$LOG_DIR/slots/$i" cardano-cli "$TX_FORMAT" "$@" --testnet-magic "$MAGIC"; then
        return 0
      else
        rc=$?
      fi
      (( rc == 75 )) || return "$rc"
    done
    sleep 0.05
  done
}
now_ms() { date +%s%3N; }
tip_slot() { cli query tip | jq -r .slot; }

# submit NAME SCHEDULED_MS ACTUAL_MS: envelope from the manifest, submit, log.
# submit NAME SCHEDULED_MS: submit (retrying while inputs are missing), then log.
# Offsets are from T0 (0 before the schedule starts).
submit() {
  local name="$1" sched="$2" file txid out first last tries=0 result deadline
  file="$LOG_DIR/tx/${name//\//_}.json"
  txid="${TXID[$name]}"
  first="$(( $(now_ms) - T0 ))"
  deadline="$(( $(now_ms) + RETRY_FOR_S * 1000 ))"
  while :; do
    tries=$((tries + 1))
    last="$(( $(now_ms) - T0 ))"
    if out="$(cli transaction submit --tx-file "$file" 2>&1)"; then
      result=ok
      break
    fi
    if [[ "$out" == *AllInputsAreSpent* ]] && [[ "$(cli query utxo --tx-in "$txid#0" --output-json 2>/dev/null | jq 'length')" == 1 ]]; then
      result="ok-on-chain"
      break
    fi
    if [[ "$out" == *BadInputsUTxO* || "$out" == *AllInputsAreSpent* ]] && (( $(now_ms) + RETRY_EVERY_S * 1000 < deadline )); then
      sleep "$RETRY_EVERY_S"
      continue
    fi
    result="error: $(tr '\n\t' '  ' <<<"$out" | cut -c1-400)"
    echo "rejected $name after $tries attempts: $(head -c 300 <<<"$out")" >&2
    break
  done
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$txid" "$sched" "$first" "$last" "$tries" "$result" >> "$LOG"
}

# 1. Funding, back to back; stop at the first rejection.
mapfile -t FUNDING < <(jq -r '.txs[] | select(.kind == "funding") | .name' "$MANIFEST")
T0="$(now_ms)"
for name in "${FUNDING[@]}"; do
  RETRY_FOR_S=0 submit "$name" 0
  tail -n 1 "$LOG" | grep -q $'\tok$' || { echo "funding $name rejected; stopping" >&2; exit 1; }
done
if (( ${#FUNDING[@]} > 0 )); then
  last="${TXID[${FUNDING[-1]}]}"
  echo "${#FUNDING[@]} funding txs submitted; waiting for $last on chain ..." >&2
  for _ in $(seq 1 240); do
    if [[ "$(cli query utxo --tx-in "$last#0" --output-json | jq 'length')" -gt 0 ]]; then
      echo "funding on chain" >&2
      break
    fi
    sleep 5
  done
  [[ "$(cli query utxo --tx-in "$last#0" --output-json | jq 'length')" -gt 0 ]] || { echo "funding not on chain after 20 minutes; stopping" >&2; exit 1; }
fi

# 2. Time 0 at slots.start.
START_SLOT="$(jq -r '.slots.start // empty' "$MANIFEST")"
if [[ -n "$START_SLOT" ]]; then
  while (( $(tip_slot) < START_SLOT )); do sleep 2; done
fi
T0="$(now_ms)"
echo "schedule started at $(date -u +%Y-%m-%dT%H:%M:%S.%3NZ) (tip slot $(tip_slot))" >&2

# 3. Scheduled releases, in order of offset.
yq -o=json '.schedule.releases' "$PLAN" |
  jq -r '.[] | . as $r | $r.select.names[] | "\(($r.at | tostring | sub("ms$"; "")))\t\(.)"' |
  sort -n -k1,1 > "$LOG_DIR/releases.tsv"
while IFS=$'\t' read -r at name; do
  wait_ms=$(( T0 + at - $(now_ms) ))
  if (( wait_ms > 0 )); then sleep "$(printf '%d.%03d' $((wait_ms / 1000)) $((wait_ms % 1000)))"; fi
  while (( $(jobs -rp | wc -l) >= CONCURRENCY )); do wait -n || true; done
  submit "$name" "$at" &
done < "$LOG_DIR/releases.tsv"
wait

ok=$(awk -F'\t' 'NR > 1 && $7 ~ /^ok/' "$LOG" | wc -l)
bad=$(awk -F'\t' 'NR > 1 && $7 !~ /^ok/' "$LOG" | wc -l)
retried=$(awk -F'\t' 'NR > 1 && $6 > 1' "$LOG" | wc -l)
echo "done: $ok accepted ($retried after retries), $bad rejected for good; log $LOG. The log is what the local node said; inclusion on chain is the outcome." >&2
