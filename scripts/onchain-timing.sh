# shellcheck shell=bash
# Compare a run's planned, submitted and on-chain timing, from its submission log
# and db-sync (sql/onchain_inclusion.sql.in, sql/onchain_blocks.sql.in).
#
# Usage (from the repository root):
#   source musashi-dbsync.env            # or another read-only db-sync env file
#   bash scripts/onchain-timing.sh RUN_DIR
#
# RUN_DIR is a run-batch.sh run directory: it needs manifest.json,
# log/submissions.tsv and the "schedule started at" line of run-batch.log. For a
# run submitted without run-batch.sh, set T0_UTC to that line's timestamp
# (e.g. T0_UTC=2026-11-23T23:56:36.805Z). Writes RUN_DIR/onchain-inclusion.tsv
# and RUN_DIR/onchain-blocks.tsv (plus the rendered .sql next to each), then
# prints the comparison from scripts/compare_onchain_timing.py.
#
# Read-only. It refuses to run unless PGOPTIONS makes the session read-only.
#
# No shebang: this container has no /usr/bin/env; invoke with `bash`.

set -euo pipefail

main() {
  if [[ $# -ne 1 ]]; then
    echo "usage: bash $0 RUN_DIR" >&2
    exit 2
  fi
  local run="${1%/}" repo_root
  repo_root="$(cd "$(dirname "$0")/.." && pwd)"
  [[ "${PGOPTIONS:-}" == *default_transaction_read_only=on* ]] || {
    echo "PGOPTIONS does not force read-only sessions; source a db-sync env file first" >&2; exit 1; }
  local manifest="$run/manifest.json" subs="$run/log/submissions.tsv"
  [[ -f "$manifest" && -f "$subs" ]] || { echo "$run lacks manifest.json or log/submissions.tsv" >&2; exit 1; }

  local t0="${T0_UTC:-}"
  if [[ -z "$t0" ]]; then
    t0="$(sed -n 's/^schedule started at \([0-9TZ:.-]*\).*/\1/p' "$run/run-batch.log" 2>/dev/null | tail -1)"
  fi
  [[ -n "$t0" ]] || { echo "no 'schedule started at' line in $run/run-batch.log; set T0_UTC" >&2; exit 1; }

  # 1. The block of every manifest transaction. The hashes are spliced in at the
  #    placeholder line (too many for a command-line argument).
  local tmpl="$repo_root/sql/onchain_inclusion.sql.in" incl="$run/onchain-inclusion.tsv"
  {
    sed '/^@TX_HASHES@$/,$d' "$tmpl"
    jq -r '.txs[].tx_id' "$manifest" |
      awk '{ printf "%s(decode('"'"'%s'"'"', '"'"'hex'"'"'))\n", (NR > 1 ? "," : ""), $1 }'
    sed '1,/^@TX_HASHES@$/d' "$tmpl"
  } > "${incl%.tsv}.sql"
  psql -X -v ON_ERROR_STOP=1 -A -F $'\t' -P footer=off -f "${incl%.tsv}.sql" > "$incl"
  local n_found n_all
  n_found=$(( $(wc -l < "$incl") - 1 ))
  n_all="$(jq '.txs | length' "$manifest")"
  echo "$n_found of $n_all transactions on chain; wrote $incl" >&2
  (( n_found > 0 )) || exit 1

  # 2. Every block from 10 minutes before the first inclusion to the last.
  local first last blocks="$run/onchain-blocks.tsv"
  first="$(awk -F'\t' 'NR > 1 { print $3; exit }' "$incl")"
  last="$(awk -F'\t' 'NR > 1 { s = $3 } END { print s }' "$incl")"
  sed -e "s/@SLOT_FIRST@/$(( first - 600 ))/" -e "s/@SLOT_LAST@/$last/" \
    "$repo_root/sql/onchain_blocks.sql.in" > "${blocks%.tsv}.sql"
  psql -X -v ON_ERROR_STOP=1 -A -F $'\t' -P footer=off -f "${blocks%.tsv}.sql" > "$blocks"
  echo "$(( $(wc -l < "$blocks") - 1 )) blocks in slots $(( first - 600 ))..$last; wrote $blocks" >&2

  # The mainnet block series, if extracted, is the reference for gaps between blocks.
  local mainnet=()
  [[ -f "$repo_root/design/analysis/data/blocks_596_668.tsv.gz" ]] && mainnet=("$repo_root/design/analysis/data/blocks_596_668.tsv.gz")
  python3 -I "$repo_root/scripts/compare_onchain_timing.py" "$t0" "$subs" "$incl" "$blocks" "${mainnet[@]}"
}

main "$@"
exit
