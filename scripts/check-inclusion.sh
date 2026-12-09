# shellcheck shell=bash
# Which of a manifest's transactions are on chain, judged from the chain rather
# than from the submission log (a transaction the local node rejected can still
# be included if another node holds it, and an accepted one can be lost).
#
# Usage (from the repository root, with the forwarded socket in place):
#   bash scripts/check-inclusion.sh MANIFEST.json LOG_DIR
#
# A transaction is included if one of its outputs is unspent at the tip, or if
# an included transaction spends one of its outputs. Queries are read-only (300
# outputs per `query utxo`). Writes LOG_DIR/inclusion.tsv (name, tx id,
# included, logged result) and prints a summary, including disagreements with
# LOG_DIR/submissions.tsv.
#
# No shebang: this container has no /usr/bin/env; invoke with `bash`.

set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "usage: bash $0 MANIFEST.json LOG_DIR" >&2
  exit 2
fi
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# The working directory (runs/, keys/, the default node socket): TX_MIMIC_WORK,
# as in run-batch.sh, or the repository root.
WORK="${TX_MIMIC_WORK:-$REPO_ROOT}"
export CARDANO_NODE_SOCKET_PATH="${CARDANO_NODE_SOCKET_PATH:-$WORK/musashi.socket}"
[[ -S "$CARDANO_NODE_SOCKET_PATH" ]] || { echo "no node socket at $CARDANO_NODE_SOCKET_PATH" >&2; exit 1; }

python3 -I - "$1" "$2" <<'PY'
import csv, json, os, subprocess, sys
manifest, log_dir = sys.argv[1], sys.argv[2]
m = json.load(open(manifest))
magic = str(m["network_magic"])
tx = {t["name"]: t for t in m["txs"]}
by_id = {t["tx_id"]: t["name"] for t in m["txs"]}
logged = {}
path = os.path.join(log_dir, "submissions.tsv")
if os.path.exists(path):
    for r in csv.DictReader(open(path), delimiter="\t"):
        logged[r["name"]] = r.get("result", "")

outs = [f"{t['tx_id']}#{j}" for t in m["txs"] for j in range(len(t["outputs"]))]
live = set()
for k in range(0, len(outs), 300):
    args = ["cardano-cli", "query", "utxo", "--testnet-magic", magic, "--output-json"]
    for o in outs[k:k + 300]:
        args += ["--tx-in", o]
    live |= set(json.loads(subprocess.check_output(args)))

included = {by_id[o.split("#")[0]] for o in live}
parents = {n: {by_id[i["utxo"].split("#")[0]] for i in t.get("inputs", []) if i["utxo"].split("#")[0] in by_id} for n, t in tx.items()}
stack = list(included)
while stack:
    for p in parents[stack.pop()]:
        if p not in included:
            included.add(p)
            stack.append(p)

with open(os.path.join(log_dir, "inclusion.tsv"), "w") as f:
    f.write("name\ttx_id\tincluded\tlogged\n")
    for n, t in tx.items():
        f.write(f"{n}\t{t['tx_id']}\t{'yes' if n in included else 'no'}\t{logged.get(n, 'not submitted')[:40]}\n")

def ok(n):
    return logged.get(n, "").startswith("ok")
sub = [n for n in tx if n in logged]
print(f"{len(tx)} transactions; {len(sub)} submitted; {len(included)} on chain")
print(f"accepted but not on chain: {sum(1 for n in sub if ok(n) and n not in included)}")
print(f"rejected but on chain:     {sum(1 for n in sub if not ok(n) and n in included)}")
print(f"(a transaction whose outputs were all spent by transactions outside this manifest would count as not on chain)")
PY
