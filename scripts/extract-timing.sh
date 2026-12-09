# shellcheck shell=bash
# Fit the layered arrival-rate model (design/design-history.md D10) from cardano-db-sync
# and write it as a hand-editable YAML timing spec with embedded provenance.
#
# Usage (from the repository root, with dbsync.env sourced):
#   source dbsync.env
#   bash scripts/extract-timing.sh OUT_YAML [N_EPOCHS [EXCLUDE_EPOCHS]]
#
# Example:
#   bash scripts/extract-timing.sh data/poc/timing.yaml
#
# The window is the last N_EPOCHS (default 73, D1) complete epochs. EXCLUDE_EPOCHS
# (default "660", D9) are left out of the fit; each is reported as a commented-out
# opt-in episode. The YAML embeds the fully rendered SQL (D3).
#
# No shebang: this container has no /usr/bin/env; invoke with `bash`.

set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "usage: bash $0 OUT_YAML [N_EPOCHS [EXCLUDE_EPOCHS]]" >&2
  exit 2
fi

OUT_YAML="$1"
N_EPOCHS="${2:-73}"
EXCLUDE_EPOCHS="${3-660}"

: "${PGHOST:?source dbsync.env first}"
[[ "$N_EPOCHS" =~ ^[0-9]+$ ]] || { echo "N_EPOCHS must be an integer" >&2; exit 2; }
[[ -z "$EXCLUDE_EPOCHS" || "$EXCLUDE_EPOCHS" =~ ^[0-9]+(,[0-9]+)*$ ]] || { echo "EXCLUDE_EPOCHS must be a comma-separated list of integers" >&2; exit 2; }
EXCLUDE_SQL="${EXCLUDE_EPOCHS:-NULL}"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMPLATE="$REPO_ROOT/sql/timing.sql.in"
mkdir -p "$(dirname "$OUT_YAML")"

q() { psql -XAtq -v ON_ERROR_STOP=1 -c "$1"; }

EPOCH_CURRENT="$(q "SELECT max(epoch_no) FROM block")"
EPOCH_LAST=$((EPOCH_CURRENT - 1))
EPOCH_FIRST=$((EPOCH_LAST - N_EPOCHS + 1))

SQL="$(sed -e "s/@EPOCH_FIRST@/$EPOCH_FIRST/g" \
           -e "s/@EPOCH_LAST@/$EPOCH_LAST/g" \
           -e "s/@EXCLUDE_EPOCHS@/$EXCLUDE_SQL/g" "$TEMPLATE")"

STARTED_UTC="$(q "SELECT to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"')")"
echo "fitting timing model over epochs $EPOCH_FIRST..$EPOCH_LAST excluding [${EXCLUDE_EPOCHS}] -> $OUT_YAML" >&2

declare -A KV=()
while IFS=$'\t' read -r k v; do KV["$k"]="$v"; done < <(printf '%s\n' "$SQL" | psql -Xq -v ON_ERROR_STOP=1 -f -)

FINISHED_UTC="$(q "SELECT to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"')")"
FINISHED_LOCAL="$(q "SELECT to_char(now() AT TIME ZONE 'America/Denver', 'YYYY-MM-DD HH24:MI:SS') || ' America/Denver'")"
SCHEMA_VERSION="$(q "SELECT stage_one || '.' || stage_two || '.' || stage_three FROM schema_version")"

{
  echo "# tx-mimic timing spec (timing schema version 1; design-history.md D10)."
  echo "#"
  echo "# Arrivals are Poisson with rate"
  echo "#   rate(t) = mean_rate × diurnal(t) × Π layers"
  echo "#   diurnal(t) = 1 + amplitude × cos(2π (hour_utc − peak_hour_utc) / 24)"
  echo "# Each layer is a multiplier that wanders (log-scale Ornstein–Uhlenbeck) by about"
  echo "# ×/÷factor over about timescale_s seconds. factor 1 disables a layer; deleting"
  echo "# all layers and setting amplitude 0 gives a plain Poisson process."
  echo "# Scale load with mean_rate; the burst pattern is unchanged."
  echo "#"
  echo "# Values below were fitted from cardano-db-sync by scripts/extract-timing.sh;"
  echo "# they may be edited by hand (record the change in the provenance note)."
  echo "timing_schema_version: 1"
  echo "mean_rate: ${KV[mean_rate]}        # transactions per second"
  echo "diurnal:"
  echo "  amplitude: ${KV[diurnal_amplitude]}"
  echo "  peak_hour_utc: ${KV[diurnal_peak_hour_utc]}"
  echo "layers:"
  echo "  - { timescale_s: 3600,   factor: ${KV[layer_3600_factor]} }    # about 1 hour"
  echo "  - { timescale_s: 14400,  factor: ${KV[layer_14400_factor]} }    # about 4 hours"
  echo "  - { timescale_s: 172800, factor: ${KV[layer_172800_factor]} }    # about 2 days"
  echo "  - { timescale_s: 864000, factor: ${KV[layer_864000_factor]} }    # about 10 days"
  echo "episodes: []"
  for k in "${!KV[@]}"; do
    if [[ "$k" =~ ^episode_epoch_([0-9]+)_multiplier$ ]]; then
      echo "# Opt-in stress scenario observed on mainnet epoch ${BASH_REMATCH[1]} (excluded from the fit):"
      echo "#   - { multiplier: ${KV[$k]}, duration_s: 432000, per_year: 1 }"
    fi
  done
  echo "provenance:"
  echo "  note: \"fitted from db-sync; not hand-edited\""
  echo "  generated_by: scripts/extract-timing.sh"
  echo "  source:"
  echo "    network: ${DBSYNC_NETWORK:-unknown}"
  echo "    dbsync_label: \"${DBSYNC_LABEL:-}\""
  echo "    dbsync_schema_version: \"$SCHEMA_VERSION\""
  echo "  window:"
  echo "    epoch_first: $EPOCH_FIRST"
  echo "    epoch_last: $EPOCH_LAST"
  echo "    n_epochs: $N_EPOCHS"
  echo "    excluded_epochs: [${EXCLUDE_EPOCHS}]"
  echo "    bins_5min: ${KV[n_bins]}"
  echo "    transactions: ${KV[n_tx]}"
  echo "  fit:"
  echo "    sigma_calibration: ${KV[sigma_calibration]}"
  echo "    layer_sigma_raw: { 3600: ${KV[layer_3600_sigma_raw]}, 14400: ${KV[layer_14400_sigma_raw]}, 172800: ${KV[layer_172800_sigma_raw]}, 864000: ${KV[layer_864000_sigma_raw]} }"
  echo "  extraction:"
  echo "    started_utc: \"$STARTED_UTC\""
  echo "    finished_utc: \"$FINISHED_UTC\""
  echo "    finished_local: \"$FINISHED_LOCAL\""
  echo "  sql: |"
  printf '%s\n' "$SQL" | sed 's/^/    /'
} > "$OUT_YAML"

echo "wrote $OUT_YAML" >&2
