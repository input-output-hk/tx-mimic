# shellcheck shell=bash
# Submit a materialised txflow manifest to Musashi with cardano-cli, following
# the plan's schedule. A stopgap until the Haskell submission client exists (D13).
#
# Usage (from the repository root, with the forwarded socket in place):
#   bash scripts/submit-manifest.sh PLAN.yaml MANIFEST.json LOG_DIR
#
# 1. Submits the funding transactions (manifest kind `funding`) in order and
#    waits until each one's first output is on chain.
# 2. Waits until the node's tip reaches the manifest's `slots.start` (validity
#    windows count from it), then takes that moment as time 0.
# 3. Submits every scheduled transaction at time 0 plus its `at` offset (from the
#    plan's schedule), as a `Tx DijkstraEra` text envelope via
#    `cardano-cli dijkstra transaction submit`.
#
# Each submission is logged to LOG_DIR/submissions.tsv (name, tx id, scheduled
# and actual offset in ms, result). A rejected transaction is logged and the run
# continues; its descendants will then be rejected too. Nothing is retried.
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
MAGIC=164
export CARDANO_NODE_SOCKET_PATH="${CARDANO_NODE_SOCKET_PATH:-$REPO_ROOT/musashi.socket}"
[[ -S "$CARDANO_NODE_SOCKET_PATH" ]] || { echo "no node socket at $CARDANO_NODE_SOCKET_PATH" >&2; exit 1; }
[[ "$(jq -r .network_magic "$MANIFEST")" == "$MAGIC" ]] || { echo "manifest is not for magic $MAGIC" >&2; exit 1; }

mkdir -p "$LOG_DIR/tx"
LOG="$LOG_DIR/submissions.tsv"
printf 'name\ttx_id\tscheduled_ms\tactual_ms\tresult\n' > "$LOG"

cli() { cardano-cli dijkstra "$@" --testnet-magic "$MAGIC"; }
now_ms() { date +%s%3N; }
tip_slot() { cli query tip | jq -r .slot; }

# submit NAME SCHEDULED_MS ACTUAL_MS: envelope from the manifest, submit, log.
submit() {
  local name="$1" sched="$2" actual="$3" file txid out
  file="$LOG_DIR/tx/${name//\//_}.json"
  jq --arg n "$name" '.txs[] | select(.name == $n) | {type: "Tx DijkstraEra", description: $n, cborHex: .cbor_hex}' "$MANIFEST" > "$file"
  txid="$(jq -r --arg n "$name" '.txs[] | select(.name == $n) | .tx_id' "$MANIFEST")"
  if out="$(cli transaction submit --tx-file "$file" 2>&1)"; then
    printf '%s\t%s\t%s\t%s\tok\n' "$name" "$txid" "$sched" "$actual" >> "$LOG"
  else
    printf '%s\t%s\t%s\t%s\terror: %s\n' "$name" "$txid" "$sched" "$actual" "$(tr '\n\t' '  ' <<<"$out" | cut -c1-400)" >> "$LOG"
    echo "rejected $name: $(head -c 300 <<<"$out")" >&2
  fi
}

# 1. Funding.
mapfile -t FUNDING < <(jq -r '.txs[] | select(.kind == "funding") | .name' "$MANIFEST")
for name in "${FUNDING[@]}"; do
  submit "$name" 0 0
  txid="$(jq -r --arg n "$name" '.txs[] | select(.name == $n) | .tx_id' "$MANIFEST")"
  echo "funding $name ($txid) submitted; waiting for it on chain ..." >&2
  for _ in $(seq 1 120); do
    if [[ "$(cli query utxo --tx-in "$txid#0" --output-json | jq 'length')" -gt 0 ]]; then
      echo "funding $name on chain" >&2
      continue 2
    fi
    sleep 5
  done
  echo "funding $name not on chain after 10 minutes; stopping" >&2
  exit 1
done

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
  submit "$name" "$at" "$(( $(now_ms) - T0 ))"
done < "$LOG_DIR/releases.tsv"

ok=$(awk -F'\t' 'NR > 1 && $5 == "ok"' "$LOG" | wc -l)
bad=$(awk -F'\t' 'NR > 1 && $5 != "ok"' "$LOG" | wc -l)
echo "done: $ok submitted, $bad rejected; log $LOG" >&2
