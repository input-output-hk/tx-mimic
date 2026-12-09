# shellcheck shell=bash
# Export the per-block series used by the timing analyses in design/analysis/.
#
# Usage (from the repository root, with dbsync.env sourced):
#   source dbsync.env
#   bash design/analysis/extract-blocks.sh [EPOCH_FIRST EPOCH_LAST]
#
# Defaults to epochs 596..668, the window analyzed on 2026-11-23. Writes
# design/analysis/data/blocks_<first>_<last>.tsv.gz (about 13.7 MB for 73 epochs; git-ignored)
# with columns epoch_no, slot_no, block_no, tx_count, size, and a .sql file beside it
# holding the exact query. No shebang: invoke with `bash`.

set -euo pipefail

: "${PGHOST:?source dbsync.env first}"
FIRST="${1:-596}"
LAST="${2:-668}"
[[ "$FIRST" =~ ^[0-9]+$ && "$LAST" =~ ^[0-9]+$ ]] || { echo "epochs must be integers" >&2; exit 2; }

OUT_DIR="$(cd "$(dirname "$0")" && pwd)/data"
mkdir -p "$OUT_DIR"
OUT="$OUT_DIR/blocks_${FIRST}_${LAST}.tsv.gz"

SQL="COPY (SELECT epoch_no, slot_no, block_no, tx_count, size FROM block WHERE epoch_no BETWEEN $FIRST AND $LAST ORDER BY id) TO STDOUT WITH (FORMAT csv, DELIMITER E'\\t', HEADER)"
printf '%s;\n' "$SQL" > "${OUT%.tsv.gz}.sql"
psql -Xq -v ON_ERROR_STOP=1 -c "$SQL" | gzip -n > "$OUT"
echo "wrote $OUT ($(($(zcat "$OUT" | wc -l) - 1)) blocks)" >&2
