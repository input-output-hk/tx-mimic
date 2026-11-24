# shellcheck shell=bash
# Compare the Rust txgen with the Haskell reference (design-history.md D24):
# for each case, both versions plan and check from the same inputs, and the
# spec (without its header comments), the report (without its first line), the
# check report and both exit codes must be identical.
#
# Usage (from the repository root, in the dev shell):
#   bash scripts/compare-txgen.sh OUT_DIR
#
# Cases: the proof-of-concept inputs over five seeds with the batch settings,
# each phase switch, deep chains, tiny runs and one 40,000-transaction run,
# plus six random edge-case tables (assets, mints, scripts, reference scripts,
# datum-only reference inputs, zero weights). Builds both versions first.
# Exit status 1 if any case differs.
#
# No shebang: this container has no /usr/bin/env; invoke with `bash`.

set -uo pipefail

[[ $# -eq 1 ]] || { echo "usage: bash $0 OUT_DIR" >&2; exit 2; }
OUT="$1"
mkdir -p "$OUT/out" "$OUT/tables"

cargo build --release --quiet -p txgen || exit 1
cabal build -v0 exe:txgen || exit 1
RS="${CARGO_TARGET_DIR:-target}/release/txgen"
HS="$(cabal list-bin -v0 exe:txgen)"

# Random edge-case tables (deterministic).
python3 - "$OUT/tables" <<'EOF'
import random, sys
cols = ["tx_hash", "size_bytes", "n_inputs", "n_outputs", "n_outputs_with_assets",
        "n_asset_entries", "n_outputs_inline_datum", "metadata_bytes", "has_validity_start",
        "n_script_inputs", "exunits_mem", "exunits_steps", "n_ref_scripts", "ref_script_bytes",
        "n_reference_inputs_datum_only", "n_mint_entries", "weight"]
for k in range(6):
    r = random.Random(k)
    with open(f"{sys.argv[1]}/t{k}.tsv", "w") as f:
        f.write("# random edge-case table (scripts/compare-txgen.sh)\n" + "\t".join(cols) + "\n")
        for i in range(r.randint(3, 40)):
            nout = r.randint(1, 12)
            a = r.choice([0, 0, 0, 1, min(3, nout), nout])
            e = a and r.choice([a, a * 2, a * 40, a * 300])
            plutus = r.random() < 0.3
            nref = r.choice([0, 0, 1, 2, 5])
            row = [f"h{i}", r.randint(150, 16000), r.randint(1, 10), nout, a, e,
                   r.choice([0, 0, 1]), r.choice([0, 0, 40, 300, 9000]), r.choice([0, 1]),
                   int(plutus), r.randint(800, 16500000) if plutus else 0,
                   r.randint(1, 12000000000) if plutus else 0,
                   nref, r.randint(1, 250000) if nref else 0, r.choice([0, 0, 1, 6]),
                   r.choice([0, 0, 1, 3, 50]), r.randint(0, 9)]
            f.write("\t".join(map(str, row)) + "\n")
EOF

n=0 same=0
run() { # NAME ARGS...
  local name=$1; shift
  local o="$OUT/out/$name"
  n=$((n + 1))
  "$HS" plan "$@" --out "$o.hs.yaml" 2> "$o.hs.err"; local hp=$?
  "$RS" plan "$@" --out "$o.rs.yaml" 2> "$o.rs.err"; local rp=$?
  "$HS" check "$@" > "$o.hs.check" 2> "$o.hs.checkerr"; local hc=$?
  "$RS" check "$@" > "$o.rs.check" 2> "$o.rs.checkerr"; local rc=$?
  if [[ $hp == "$rp" && $hc == "$rc" ]] \
    && cmp -s <(grep -v '^#' "$o.hs.yaml") <(grep -v '^#' "$o.rs.yaml") \
    && cmp -s <(tail -n +2 "$o.hs.report.yaml") <(tail -n +2 "$o.rs.report.yaml") \
    && cmp -s "$o.hs.check" "$o.rs.check" \
    && cmp -s "$o.hs.checkerr" "$o.rs.checkerr"; then
    same=$((same + 1))
  else
    echo "DIFFER: $name (plan exit $hp/$rp, check exit $hc/$rc); outputs in $o.*"
  fi
}

POC=(--shape data/poc/tx_shape.tsv.gz --timing data/poc/timing.yaml)
for seed in 1 2 3 4 5; do
  run "batch-$seed" "${POC[@]}" --count 10000 --duration 1h --seed "$seed" --lag 300s --start-hour-utc 4.5
  run "lag60-$seed" "${POC[@]}" --count 10000 --duration 1h --seed "$seed" --lag 60s --start-hour-utc 13
  run "phase1-$seed" "${POC[@]}" --count 3000 --duration 30m --seed "$seed" --no-assets --no-scripts
  run "phase2-$seed" "${POC[@]}" --count 3000 --duration 30m --seed "$seed" --no-scripts
  run "no-assets-$seed" "${POC[@]}" --count 3000 --duration 30m --seed "$seed" --no-assets
  run "no-padding-$seed" "${POC[@]}" --count 2000 --duration 20m --seed "$seed" --no-padding --no-cleanup
  run "deep-$seed" "${POC[@]}" --count 5000 --duration 2h --seed "$seed" --max-depth 3 --lag 10s --inline-datums
  run "tiny-$seed" "${POC[@]}" --count 7 --duration 90s --seed "$seed"
  for t in "$OUT"/tables/*.tsv; do
    run "$(basename "$t" .tsv)-$seed" --shape "$t" --timing data/poc/timing.yaml --count 1500 --duration 15m --seed "$seed" --lag 20s
  done
done
run "big" "${POC[@]}" --count 40000 --duration 4h --seed 99 --lag 300s --start-hour-utc 22

echo "cases: $n, identical: $same, differing: $((n - same))"
[[ $same == "$n" ]]
