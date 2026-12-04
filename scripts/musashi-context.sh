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
# The era is the node's: `conway` or `dijkstra` (anything else is refused). The
# respun Musashi (2026-12-04) starts in Conway and hard-forks to Dijkstra on
# chain; txflow encodes for whichever the context names. The queries are
# cardano-cli's era-independent `query` commands, so they work in either era.
# A comment line `# epoch_end_slot: N` gives the first slot of the next epoch,
# the earliest a hard fork can take effect (run-batch.sh's era guard reads it).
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

query() { cardano-cli query "$@" --testnet-magic "$MAGIC"; }

TIP_JSON="$(query tip)"
ERA="$(jq -r '.era | ascii_downcase' <<<"$TIP_JSON")"
TIP_SLOT="$(jq -r .slot <<<"$TIP_JSON")"
EPOCH_END_SLOT=$(( TIP_SLOT + $(jq -r .slotsToEpochEnd <<<"$TIP_JSON") ))
# The schedule starts DELAY slots after the later of the tip and the
# wall-clock slot: the tip can trail the clock by a gap between blocks (166 s
# on 2026-12-02, which started that run 2.4 min before the time run-batch.sh
# announced). Musashi's slots are 1 s from the Shelley genesis systemStart.
SYSTEM_START="${SYSTEM_START:-$(jq -r .systemStart "$REPO_ROOT/nix/musashi/shelley-genesis.json")}"
NOW_SLOT=$(( $(date -u +%s) - $(date -u -d "$SYSTEM_START" +%s) ))
BASE_SLOT=$(( NOW_SLOT > TIP_SLOT ? NOW_SLOT : TIP_SLOT ))
[[ "$ERA" == conway || "$ERA" == dijkstra ]] || { echo "node reports era $ERA, expected Conway or Dijkstra" >&2; exit 1; }

query protocol-parameters --out-file "$OUT_DIR/musashi-pparams.json"

# Only ADA-only UTxOs without datums or reference scripts may fund a txflow run.
UTXOS="$(query utxo --address "$(cat "$ADDR_FILE")" --output-json |
  jq -r 'to_entries[]
         | select((.value.value | keys) == ["lovelace"]
                  and .value.referenceScript == null
                  and .value.datum == null and .value.inlineDatum == null and .value.datumhash == null)
         | "    - { utxo: \"\(.key)\", lovelace: \(.value.value.lovelace) }"')"
[[ -n "$UTXOS" ]] || { echo "no ADA-only UTxOs at $(cat "$ADDR_FILE")" >&2; exit 1; }

{
  echo "# txflow chain context for Musashi, written by scripts/musashi-context.sh"
  echo "# at $(date -u +%Y-%m-%dT%H:%M:%SZ) from node tip slot $TIP_SLOT (wall-clock slot $NOW_SLOT). Rebuild before a real run."
  echo "# epoch_end_slot: $EPOCH_END_SLOT"
  echo "network: testnet"
  echo "magic: $MAGIC"
  echo "era: $ERA"
  echo "pparams_file: musashi-pparams.json"
  echo "slots: { start: $((BASE_SLOT + DELAY)), tip: $TIP_SLOT }"
  echo "funding:"
  echo "  signing_key_file: $SKEY"
  echo "  utxos:"
  echo "$UTXOS"
} > "$OUT_DIR/musashi-context.yaml"

echo "wrote $OUT_DIR/musashi-context.yaml (era $ERA, tip slot $TIP_SLOT, $(( NOW_SLOT - TIP_SLOT )) s behind the clock; $(grep -c 'utxo:' "$OUT_DIR/musashi-context.yaml") funding UTxOs)" >&2
