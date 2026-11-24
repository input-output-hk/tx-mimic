# shellcheck shell=bash
# Write a txflow chain context for Musashi from live node queries (D17).
#
# Usage (from the repository root, with Brian's forwarded socket in place):
#   bash scripts/musashi-context.sh OUT_DIR [START_DELAY_SLOTS]
#
# Queries the node through ./musashi.socket (read-only: tip, protocol
# parameters, UTxOs) and writes
#   OUT_DIR/musashi-pparams.json   cardano-cli's protocol parameters
#   OUT_DIR/musashi-context.yaml   txflow context: era, magic, pparams_file,
#                                  slots, and funding (the run key's path and
#                                  its ADA-only UTxOs)
# `slots.start` is the current tip plus START_DELAY_SLOTS (default 60, i.e. one
# minute on Musashi's 1-second slots): the slot the schedule is expected to start
# in. txflow reads it only for transactions with a validity window, so rebuild the
# context just before a real run.
#
# The context names the signing key by path (keys/musashi-payment.skey); it never
# contains key material. OUT_DIR should be git-ignored or a scratch directory.
#
# No shebang: this container has no /usr/bin/env; invoke with `bash`.

set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "usage: bash $0 OUT_DIR [START_DELAY_SLOTS]" >&2
  exit 2
fi
OUT_DIR="$1"
DELAY="${2:-60}"
[[ "$DELAY" =~ ^[0-9]+$ ]] || { echo "START_DELAY_SLOTS must be an integer" >&2; exit 2; }

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MAGIC=164
KEYS_DIR="${KEYS_DIR:-$REPO_ROOT/keys}"
SKEY="$KEYS_DIR/musashi-payment.skey"
ADDR_FILE="$KEYS_DIR/musashi-payment.address"
export CARDANO_NODE_SOCKET_PATH="${CARDANO_NODE_SOCKET_PATH:-$REPO_ROOT/musashi.socket}"

[[ -S "$CARDANO_NODE_SOCKET_PATH" ]] || { echo "no node socket at $CARDANO_NODE_SOCKET_PATH" >&2; exit 1; }
[[ -f "$SKEY" && -f "$ADDR_FILE" ]] || { echo "missing $KEYS_DIR/musashi-payment.{skey,address}" >&2; exit 1; }
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

cli() { cardano-cli dijkstra "$@" --testnet-magic "$MAGIC"; }

TIP_JSON="$(cli query tip)"
ERA="$(jq -r .era <<<"$TIP_JSON")"
TIP_SLOT="$(jq -r .slot <<<"$TIP_JSON")"
[[ "$ERA" == "Dijkstra" ]] || { echo "node reports era $ERA, expected Dijkstra" >&2; exit 1; }

cli query protocol-parameters --out-file "$OUT_DIR/musashi-pparams.json"

# Only ADA-only UTxOs without datums or reference scripts may fund a txflow run.
UTXOS="$(cli query utxo --address "$(cat "$ADDR_FILE")" --output-json |
  jq -r 'to_entries[]
         | select((.value.value | keys) == ["lovelace"]
                  and .value.referenceScript == null
                  and .value.datum == null and .value.inlineDatum == null and .value.datumhash == null)
         | "    - { utxo: \"\(.key)\", lovelace: \(.value.value.lovelace) }"')"
[[ -n "$UTXOS" ]] || { echo "no ADA-only UTxOs at $(cat "$ADDR_FILE")" >&2; exit 1; }

{
  echo "# txflow chain context for Musashi, written by scripts/musashi-context.sh"
  echo "# at $(date -u +%Y-%m-%dT%H:%M:%SZ) from node tip slot $TIP_SLOT. Rebuild before a real run."
  echo "network: testnet"
  echo "magic: $MAGIC"
  echo "era: dijkstra"
  echo "pparams_file: musashi-pparams.json"
  echo "slots: { start: $((TIP_SLOT + DELAY)), tip: $TIP_SLOT }"
  echo "funding:"
  echo "  signing_key_file: $SKEY"
  echo "  utxos:"
  echo "$UTXOS"
} > "$OUT_DIR/musashi-context.yaml"

echo "wrote $OUT_DIR/musashi-context.yaml (tip slot $TIP_SLOT, $(grep -c 'utxo:' "$OUT_DIR/musashi-context.yaml") funding UTxOs)" >&2
