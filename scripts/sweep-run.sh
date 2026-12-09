# shellcheck shell=bash
# Sweep a txflow run's address back to the funding wallet, burning any tokens
# left there.
#
# Usage (from the repository root, with the Musashi node socket in place):
#   bash scripts/sweep-run.sh RUN_DIR
#
# RUN_DIR holds the run's plan.yaml, musashi-context.yaml and manifest.json.
#
# The run key: RUN_DIR/run.skey, written with `txflow run-key` if it is missing
# (git-ignored, mode 600). Its address must equal the manifest's run_address.
#
# What it sends:
#   - every UTxO at the run address goes to the wallet in keys/musashi-payment.address,
#     in chunks that keep each transaction under the size and reference-script limits;
#   - leftover tokens are burned. txflow's policies are `InvalidBefore N` native
#     scripts with no key (data-model.md, "Native assets"), so the burn is
#     witnessed by the script alone.
# Then it waits until every sweep transaction is on chain.
#
# Not swept: unused burner fuel at the burner script address, since spending it
# needs the burner's Plutus script; scripts/stranded-fuel.sh counts it.
#
# Output files, in RUN_DIR/sweep/:
#   utxos.json   the run address's UTxOs before the sweep
#   policy-*.json
#   NNN.raw / NNN.signed
#   sweep.tsv    one line per transaction: chunk, tx_id, inputs, lovelace, burned entries
#
# Environment:
#   DRY_RUN=1  build and sign, but do not submit
#   REUSE_UTXOS=1  use RUN_DIR/sweep/utxos.json from an earlier (dry) run instead of re-querying
#   TXFLOW     txflow binary (default: built by scripts/txflow.sh)
#   TX_MIMIC_WORK [the repository root]  the working directory, as in run-batch.sh
#   KEYS_DIR [WORK/keys]  musashi-payment.address, where the sweep sends the funds
#   CARDANO_NODE_SOCKET_PATH [WORK/musashi.socket]   MAGIC [164]
#
# No shebang: this container has no /usr/bin/env; invoke with `bash`.

set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: bash $0 RUN_DIR" >&2
  exit 2
fi
RUN_DIR="${1%/}"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# The working directory (runs/, keys/, the default node socket): TX_MIMIC_WORK,
# as in run-batch.sh, or the repository root.
WORK="${TX_MIMIC_WORK:-$REPO_ROOT}"
MAGIC="${MAGIC:-164}"
TXFLOW="${TXFLOW:-$(bash "$REPO_ROOT/scripts/txflow.sh")}"
DRY_RUN="${DRY_RUN:-0}"
# Per-transaction budgets, well inside maxTxSize (16,384) and the 200 KiB reference-script cap.
MAX_BYTES=12000
MAX_INPUTS=200
MAX_REF_BYTES=150000
export CARDANO_NODE_SOCKET_PATH="${CARDANO_NODE_SOCKET_PATH:-$WORK/musashi.socket}"

MANIFEST="$RUN_DIR/manifest.json"
SKEY="$RUN_DIR/run.skey"
OUT="$RUN_DIR/sweep"
WALLET="$(cat "${KEYS_DIR:-$WORK/keys}/musashi-payment.address")"
[[ -S "$CARDANO_NODE_SOCKET_PATH" ]] || { echo "no node socket at $CARDANO_NODE_SOCKET_PATH" >&2; exit 1; }
[[ -f "$MANIFEST" ]] || { echo "missing $MANIFEST" >&2; exit 1; }
mkdir -p "$OUT"

# The sweep builds new transactions, so it uses the node's era now (Conway or
# Dijkstra), not the manifest's.
ERA="$(cardano-cli query tip --testnet-magic "$MAGIC" | jq -r '.era | ascii_downcase')"
[[ "$ERA" == conway || "$ERA" == dijkstra ]] || { echo "node reports era $ERA, expected Conway or Dijkstra" >&2; exit 1; }
cli() { cardano-cli "$ERA" "$@"; }

# 1. The run key.
if [[ ! -f "$SKEY" ]]; then
  (umask 077; "$TXFLOW" run-key --context "$RUN_DIR/musashi-context.yaml" --output "$SKEY" "$RUN_DIR/plan.yaml")
  chmod 600 "$SKEY"
fi
# In a checkout, the run key must never be committable (no such guard in the package).
if git -C "$REPO_ROOT" rev-parse --is-inside-work-tree > /dev/null 2>&1; then
  git -C "$REPO_ROOT" check-ignore -q "$SKEY" || { echo "$SKEY is not git-ignored; refusing" >&2; exit 1; }
fi
RUN_ADDR="$(jq -r .run_address "$MANIFEST")"
VKEY="$OUT/run.vkey"
cardano-cli key verification-key --signing-key-file "$SKEY" --verification-key-file "$VKEY"
DERIVED="$(cli address build --payment-verification-key-file "$VKEY" --testnet-magic "$MAGIC")"
[[ "$DERIVED" == "$RUN_ADDR" ]] || { echo "run key's address $DERIVED is not the manifest's $RUN_ADDR" >&2; exit 1; }

# 2. What is there.
if [[ "${REUSE_UTXOS:-0}" == 1 && -s "$OUT/utxos.json" ]]; then
  echo "reusing $OUT/utxos.json" >&2
else
  echo "querying $RUN_ADDR (slow on Musashi: minutes) ..." >&2
  cli query utxo --address "$RUN_ADDR" --testnet-magic "$MAGIC" --output-json > "$OUT/utxos.json"
fi
N_UTXO="$(jq length "$OUT/utxos.json")"
echo "$N_UTXO UTxOs, $(jq '[.[]|.value.lovelace]|add // 0' "$OUT/utxos.json") lovelace" >&2
(( N_UTXO > 0 )) || { echo "nothing to sweep" >&2; exit 0; }

# 3. Policy scripts (InvalidBefore N), checked against the manifest's policy ids.
declare -A POLICY_FILE POLICY_SLOT
while IFS=$'\t' read -r pid slot; do
  f="$OUT/policy-$pid.json"
  printf '{"type":"after","slot":%d}\n' "$slot" > "$f"
  [[ "$(cli transaction policyid --script-file "$f")" == "$pid" ]] || { echo "policy $pid is not InvalidBefore $slot" >&2; exit 1; }
  POLICY_FILE[$pid]="$f"
  POLICY_SLOT[$pid]="$slot"
done < <(jq -r '.policies // {} | to_entries[] | select(.value.after_slot != null) | [.value.policy_id, .value.after_slot] | @tsv' "$MANIFEST")

# 4. Chunks: greedy over UTxOs, sized by an estimate of each one's bytes.
#    Each chunk: {ins: [txin], burn: {policy: {asset: qty}}, lovelace}.
jq -c --argjson maxb "$MAX_BYTES" --argjson maxi "$MAX_INPUTS" --argjson maxr "$MAX_REF_BYTES" '
  def toks: .value.value | del(.lovelace);
  def refbytes: ((.value.referenceScript.script.cborHex // "") | length / 2);
  def cost($pols): 37 + ([toks | to_entries[] | .key as $p | .value | keys[] | (length / 2) + 8] | add // 0)
                      + 45 * ([toks | keys[] | select(($pols | index(.)) == null)] | length);
  to_entries
  | reduce .[] as $u ({done: [], cur: {ins: [], burn: {}, lovelace: 0, bytes: 300, ref: 0}};
      ($u | refbytes) as $r
      | (.cur.burn | keys) as $pols
      | ($u | cost($pols)) as $c
      | (if (.cur.ins | length) > 0 and ((.cur.bytes + $c) > $maxb or (.cur.ins | length) >= $maxi or (.cur.ref + $r) > $maxr)
         then .done += [.cur] | .cur = {ins: [], burn: {}, lovelace: 0, bytes: 300, ref: 0} else . end)
      | (.cur.burn | keys) as $pols2
      | .cur.bytes += ($u | cost($pols2))
      | .cur.ref += $r
      | .cur.ins += [$u.key]
      | .cur.lovelace += $u.value.value.lovelace
      | reduce ($u | toks | to_entries[] | .key as $p | .value | to_entries[] | {p: $p, a: .key, q: .value}) as $t
          (.; .cur.burn[$t.p][$t.a] += $t.q))
  | .done + [.cur] | .[] | del(.bytes, .ref)
' <(jq 'with_entries(.value = {value: .value.value, referenceScript: .value.referenceScript})' "$OUT/utxos.json") > "$OUT/chunks.jsonl"
N_CHUNKS="$(wc -l < "$OUT/chunks.jsonl")"
echo "$N_CHUNKS sweep transactions" >&2

# 5. Build, sign, submit. cardano-cli takes one --mint (after the outputs) covering
#    every policy, then one --mint-script-file per policy; a value starting with "-"
#    reads as an option, hence the leading "0 + ".
: > "$OUT/sweep.tsv"
k=0
while IFS= read -r chunk; do
  k=$((k + 1))
  id="$(printf '%03d' "$k")"
  ins=()
  args=()
  while IFS= read -r i; do ins+=(--tx-in "$i"); done < <(jq -r '.ins[]' <<<"$chunk")
  before=0
  mint="0"
  while IFS=$'\t' read -r pid value; do
    [[ -n "${POLICY_FILE[$pid]:-}" ]] || { echo "token of unknown policy $pid in chunk $id" >&2; exit 1; }
    mint+=" + $value"
    args+=(--mint-script-file "${POLICY_FILE[$pid]}")
    (( POLICY_SLOT[$pid] > before )) && before="${POLICY_SLOT[$pid]}"
  done < <(jq -r '.burn | to_entries[] | .key as $p | [$p, ([.value | to_entries[] | "-\(.value) \($p).\(.key)"] | join(" + "))] | @tsv' <<<"$chunk")
  (( ${#args[@]} > 0 )) && args=(--mint "$mint" "${args[@]}")
  (( before > 0 )) && args+=(--invalid-before "$before")
  cli transaction build --testnet-magic "$MAGIC" "${ins[@]}" --change-address "$WALLET" "${args[@]}" --out-file "$OUT/$id.raw" > /dev/null
  cli transaction sign --tx-body-file "$OUT/$id.raw" --signing-key-file "$SKEY" --testnet-magic "$MAGIC" --out-file "$OUT/$id.signed"
  txid="$(cli transaction txid --tx-file "$OUT/$id.signed" | jq -r .txhash)"
  burned="$(jq '[.burn[] | length] | add // 0' <<<"$chunk")"
  if [[ "$DRY_RUN" != 1 ]]; then cli transaction submit --testnet-magic "$MAGIC" --tx-file "$OUT/$id.signed" > /dev/null; fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$txid" "$(jq '.ins | length' <<<"$chunk")" "$(jq .lovelace <<<"$chunk")" "$burned" >> "$OUT/sweep.tsv"
  echo "$id $txid: $(jq '.ins | length' <<<"$chunk") inputs, $burned token entries burned" >&2
done < "$OUT/chunks.jsonl"
[[ "$DRY_RUN" == 1 ]] && { echo "dry run: nothing submitted" >&2; exit 0; }

# 6. Wait for every sweep output on chain (by tx-in queries, which are fast).
deadline=$(( $(date +%s) + 900 ))
while IFS=$'\t' read -r _ txid _; do
  until [[ "$(cli query utxo --tx-in "$txid#0" --testnet-magic "$MAGIC" --output-json | jq length)" == 1 ]]; do
    (( $(date +%s) < deadline )) || { echo "timed out waiting for $txid" >&2; exit 1; }
    sleep 5
  done
done < "$OUT/sweep.tsv"
echo "swept: $(awk -F'\t' '{n += $3; l += $4} END {printf "%d UTxOs, %.6f tADA before fees", n, l / 1e6}' "$OUT/sweep.tsv") to $WALLET in $N_CHUNKS transactions, all on chain" >&2
