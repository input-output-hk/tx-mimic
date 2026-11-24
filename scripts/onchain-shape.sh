# shellcheck shell=bash
# Measure a run's transactions as included on chain, from db-sync
# (sql/onchain_shape.sql.in), and compare them with the shape table.
#
# Usage (from the repository root):
#   source musashi-dbsync.env            # or another read-only db-sync env file
#   bash scripts/onchain-shape.sh MANIFEST.json OUT.tsv [NAME_PREFIX] [SHAPE_TABLE]
#
# NAME_PREFIX selects manifest transactions by name (default `t`, the workload;
# `''` for all). SHAPE_TABLE defaults to data/poc/tx_shape.tsv.gz. Writes OUT.tsv
# (one row per transaction found on chain) and OUT.sql (the rendered query), then
# prints the comparison from analysis/compare_onchain_shape.py.
#
# Read-only. It refuses to run unless PGOPTIONS makes the session read-only.
#
# No shebang: this container has no /usr/bin/env; invoke with `bash`.

set -euo pipefail

main() {
  if [[ $# -lt 2 ]]; then
    echo "usage: bash $0 MANIFEST.json OUT.tsv [NAME_PREFIX] [SHAPE_TABLE]" >&2
    exit 2
  fi
  local manifest="$1" out="$2" prefix="${3-t}" shape="${4:-}"
  local repo_root
  repo_root="$(cd "$(dirname "$0")/.." && pwd)"
  [[ -n "$shape" ]] || shape="$repo_root/data/poc/tx_shape.tsv.gz"
  [[ "${PGOPTIONS:-}" == *default_transaction_read_only=on* ]] || {
    echo "PGOPTIONS does not force read-only sessions; source a db-sync env file first" >&2; exit 1; }

  local sql="${out%.tsv}.sql" template="$repo_root/sql/onchain_shape.sql.in" n
  n="$(jq --arg p "$prefix" '[.txs[] | select(.name | startswith($p))] | length' "$manifest")"
  (( n > 0 )) || { echo "no transactions named $prefix* in $manifest" >&2; exit 1; }
  # Splice the hashes in at the placeholder line (too many for a command-line argument).
  {
    sed '/^@TX_HASHES@$/,$d' "$template"
    jq -r --arg p "$prefix" '.txs[] | select(.name | startswith($p)) | .tx_id' "$manifest" |
      awk '{ printf "%s(decode('"'"'%s'"'"', '"'"'hex'"'"'))\n", (NR > 1 ? "," : ""), $1 }'
    sed '1,/^@TX_HASHES@$/d' "$template"
  } > "$sql"

  psql -X -v ON_ERROR_STOP=1 -A -F $'\t' -P footer=off -f "$sql" > "$out"
  echo "$(( $(wc -l < "$out") - 1 )) of $n transactions on chain; wrote $out" >&2
  python3 -I "$repo_root/analysis/compare_onchain_shape.py" "$out" "$shape"
}

main "$@"
exit
