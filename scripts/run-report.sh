# shellcheck shell=bash
# A run's timing report from its own logs, without db-sync (design/design-history.md
# D26): send lag and late sends, inclusion latency from the on-chain slots
# txflow logged, the mempool's fill and census, overall and by 5-minute window.
# run-batch.sh writes it at the end of every run; this reruns it, for example
# on a run directory copied from elsewhere.
#
# Usage (from the repository root, or `run-report` in the tx-mimic image):
#   bash scripts/run-report.sh RUN_DIR
#
# Environment: LATE_MS [10000]; SYSTEM_START [systemStart of the packaged
# Musashi Shelley genesis, nix/musashi/shelley-genesis.json].
# Writes RUN_DIR/report.txt and RUN_DIR/report-windows.tsv; prints the report.
#
# No shebang: this container has no /usr/bin/env; invoke with `bash`.

set -euo pipefail

[[ $# -eq 1 ]] || { echo "usage: bash $0 RUN_DIR" >&2; exit 2; }
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SYSTEM_START="${SYSTEM_START:-$(jq -r .systemStart "$REPO_ROOT/nix/musashi/shelley-genesis.json")}"
exec python3 -I "$REPO_ROOT/scripts/run_report.py" "$1" "$SYSTEM_START" --late-ms "${LATE_MS:-10000}"
