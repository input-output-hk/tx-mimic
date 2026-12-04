# shellcheck shell=bash
# Validate a tx-mimic plan against txflow offline: `txflow check`, then `txflow
# materialise` against txflow's public dummy chain context (a well-known key
# that controls no funds, and a fake UTxO) with Musashi's protocol parameters
# (data/musashi-pparams.json, or PPARAMS=FILE), then compare the built sizes with
# the plan's padding targets. Nothing is submitted; the built transactions are
# valid in shape only.
#
# Usage (from the repository root):
#   bash scripts/txflow-offline-check.sh PLAN.yaml [OUT_DIR]
#   ERA=conway bash scripts/txflow-offline-check.sh PLAN.yaml [OUT_DIR]   # Conway encoding
#
# Writes OUT_DIR/<plan>.offline-context.yaml and OUT_DIR/<plan>.manifest.json
# (OUT_DIR defaults to the plan's directory) and prints a size summary. Builds
# txflow (scripts/txflow.sh, D27) first if it is missing.
#
# No shebang: this container has no /usr/bin/env; invoke with `bash`.

set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "usage: bash $0 PLAN.yaml [OUT_DIR]" >&2
  exit 2
fi

PLAN="$1"
OUT_DIR="${2:-$(dirname "$PLAN")}"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TXFLOW_DIR="$(bash "$REPO_ROOT/scripts/txflow.sh" --src)"
TXFLOW="${TXFLOW:-$(bash "$REPO_ROOT/scripts/txflow.sh")}"
BASE="$(basename "${PLAN%.yaml}")"
CTX="$OUT_DIR/$BASE.offline-context.yaml"
MANIFEST="$OUT_DIR/$BASE.manifest.json"

mkdir -p "$OUT_DIR"

# The demo context with one fake UTxO of 10^9 ADA, enough for any plan's
# sources, and Musashi's protocol parameters (PPARAMS; default the committed
# snapshot), which script costs need: cost models, execution prices and limits.
PPARAMS="${PPARAMS:-$REPO_ROOT/data/musashi-pparams.json}"
PPARAMS="$(cd "$(dirname "$PPARAMS")" && pwd)/$(basename "$PPARAMS")"
[[ -r "$PPARAMS" ]] || { echo "cannot read protocol parameters $PPARAMS" >&2; exit 1; }
# ERA [dijkstra]: the encoding to build (`conway` before Musashi's hard fork).
ERA="${ERA:-dijkstra}"
[[ "$ERA" == conway || "$ERA" == dijkstra ]] || { echo "ERA must be conway or dijkstra" >&2; exit 1; }
sed -e 's/lovelace: 1000000000$/lovelace: 1000000000000000/' \
    -e "s/^era: [a-z]*/era: $ERA/" \
    -e '/^pparams:$/,/^funding:$/{/^funding:$/!d}' \
    -e "s|^funding:$|pparams_file: $PPARAMS\nfunding:|" \
    "$TXFLOW_DIR/examples/demo-context.yaml" > "$CTX"
grep -q 'lovelace: 1000000000000000$' "$CTX" || { echo "could not enlarge the demo context's funding UTxO" >&2; exit 1; }
grep -q '^pparams_file: ' "$CTX" || { echo "could not point the demo context at $PPARAMS" >&2; exit 1; }
grep -q "^era: $ERA" "$CTX" || { echo "could not set the demo context's era to $ERA" >&2; exit 1; }

echo "== txflow check" >&2
"$TXFLOW" check "$PLAN"
echo "== txflow materialise" >&2
"$TXFLOW" materialise --context "$CTX" -o "$MANIFEST" "$PLAN"

echo "== sizes (built vs plan)" >&2
yq -o=json '.txs | to_entries | map({"key": .key, "value": (.value.outputs | map(.pad_bytes // 0) | max)}) | from_entries' "$PLAN" \
  | jq -r --slurpfile m "$MANIFEST" '
      . as $pad
      | [$m[0].txs[] | select(.kind == "experiment") | {name, size, target: ($pad[.name] // 0)}] as $t
      | ($t | map(select(.target > 0))) as $padded
      | ($t | map(select(.target == 0))) as $plain
      | "experiment txs:      \($t | length)",
        "padded:              \($padded | length)",
        "  reached target:    \($padded | map(select(.size >= .target)) | length)",
        "  overshoot max:     \(if ($padded | length) > 0 then ($padded | map(.size - .target) | max) else 0 end) bytes",
        "unpadded:            \($plain | length)",
        "total bytes:         \($t | map(.size) | add)",
        "funding txs:         \($m[0].txs | map(select(.kind == "funding")) | length)"'
echo "manifest: $MANIFEST" >&2
