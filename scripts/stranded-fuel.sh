# shellcheck shell=bash
# Burner fuel a run left at the burner script address: the fuel outputs that
# `txflow fund` created for the run's script transactions and that are still
# unspent. A script transaction spends its fuel when it runs, so fuel is left
# only for script transactions that were never sent, never included, or
# rejected. sweep-run.sh cannot recover it (spending it needs the burner's
# Plutus script), so it counts against the run's cost.
#
# Usage: bash scripts/stranded-fuel.sh RUN_DIR
# (or `stranded-fuel RUN_DIR` from the package; run-batch calls it after the
# sweep). Queries are read-only, 300 outputs per `query utxo`. Writes
# RUN_DIR/stranded-fuel.tsv (transaction name, fuel UTxO, lovelace) and prints
# one summary line.
#
# Environment: CARDANO_NODE_SOCKET_PATH [TX_MIMIC_WORK/musashi.socket], with
# TX_MIMIC_WORK [the repository root].
#
# No shebang: this container has no /usr/bin/env; invoke with `bash`.
set -euo pipefail
if [[ $# -ne 1 ]]; then
  echo "usage: bash $0 RUN_DIR" >&2
  exit 2
fi
RUN_DIR="${1%/}"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${TX_MIMIC_WORK:-$REPO_ROOT}"
export CARDANO_NODE_SOCKET_PATH="${CARDANO_NODE_SOCKET_PATH:-$WORK/musashi.socket}"
[[ -S "$CARDANO_NODE_SOCKET_PATH" ]] || { echo "no node socket at $CARDANO_NODE_SOCKET_PATH" >&2; exit 1; }
[[ -f "$RUN_DIR/manifest.json" ]] || { echo "missing $RUN_DIR/manifest.json" >&2; exit 1; }
python3 -I - "$RUN_DIR" <<'PY'
import json, os, subprocess, sys
run_dir = sys.argv[1]
m = json.load(open(os.path.join(run_dir, "manifest.json")))
magic = str(m["network_magic"])
outputs = {t["tx_id"]: t["outputs"] for t in m["txs"]}
fuel = []  # (transaction name, fuel UTxO, lovelace)
for t in m["txs"]:
    for i in t.get("inputs", []):
        if i.get("ref", "").endswith(":fuel"):
            txid, ix = i["utxo"].split("#")
            fuel.append((t["name"], i["utxo"], outputs.get(txid, [0] * (int(ix) + 1))[int(ix)]))
live = set()
for k in range(0, len(fuel), 300):
    args = ["cardano-cli", "query", "utxo", "--testnet-magic", magic, "--output-json"]
    for _, u, _ in fuel[k:k + 300]:
        args += ["--tx-in", u]
    live |= set(json.loads(subprocess.check_output(args)))
left = [f for f in fuel if f[1] in live]
with open(os.path.join(run_dir, "stranded-fuel.tsv"), "w") as f:
    f.write("name\tutxo\tlovelace\n")
    for n, u, v in left:
        f.write(f"{n}\t{u}\t{v}\n")
total = sum(v for _, _, v in left)
print(f"stranded:   {len(left)} of {len(fuel)} burner fuel outputs unspent, {total / 1e6:.6f} tADA at the burner script (not recoverable by sweep-run; {os.path.join(run_dir, 'stranded-fuel.tsv')})")
PY
