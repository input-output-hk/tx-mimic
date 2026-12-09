"""Compare a run's on-chain shape (scripts/onchain-shape.sh) with the shape table.

Usage: python3 -I scripts/compare_onchain_shape.py ONCHAIN.tsv SHAPE_TABLE.tsv.gz

Shape-table rows are weighted by their `weight` column. Prints one line per
statistic: mainnet (weighted), on chain. Known, accepted differences for txflow
runs: sizes about 75 bytes larger and metadata on every transaction (txflow's
attribution metadata, design/design-history.md D18); one script input per Plutus
transaction (D22); the input count includes the burner's fuel input.
"""

import sys

import numpy as np
import pandas as pd


def main(onchain_path: str, shape_path: str) -> None:
    mu = pd.read_csv(onchain_path, sep="\t")
    mn = pd.read_csv(shape_path, sep="\t", comment="#")
    w = mn["weight"].astype(float)
    w = w / w.sum()

    def wmean(x):
        return float((x * w).sum())

    def wshare(mask):
        return float(w[mask].sum())

    def wquantile(x, q):
        order = np.argsort(x.to_numpy())
        cum = np.cumsum(w.to_numpy()[order])
        return float(x.to_numpy()[order][np.searchsorted(cum, q)])

    plutus_mn = mn.exunits_mem > 0
    plutus_mu = mu.exunits_mem > 0
    wp = w[plutus_mn] / w[plutus_mn].sum()
    rows = [
        ("size bytes, mean", wmean(mn.size_bytes), mu["size"].mean(), "{:.0f}"),
        *[(f"size bytes, p{int(q * 100)}", wquantile(mn.size_bytes, q), mu["size"].quantile(q), "{:.0f}") for q in (0.5, 0.9, 0.99)],
        ("inputs, mean", wmean(mn.n_inputs), mu.n_inputs.mean(), "{:.2f}"),
        ("outputs, mean", wmean(mn.n_outputs), mu.n_outputs.mean(), "{:.2f}"),
        ("share with asset outputs", wshare(mn.n_outputs_with_assets > 0), (mu.n_outputs_with_assets > 0).mean(), "{:.3f}"),
        ("asset entries, mean", wmean(mn.n_asset_entries), mu.n_asset_entries.mean(), "{:.2f}"),
        ("share minting", wshare(mn.n_mint_entries != 0), (mu.n_mint_entries > 0).mean(), "{:.3f}"),
        ("share with metadata", wshare(mn.metadata_bytes > 0), (mu.metadata_bytes > 0).mean(), "{:.3f}"),
        ("share with validity start", wmean(mn.has_validity_start), mu.has_validity_start.mean(), "{:.3f}"),
        ("share running Plutus", wshare(plutus_mn), plutus_mu.mean(), "{:.3f}"),
        ("Plutus txs, mean memory", float((mn.exunits_mem[plutus_mn] * wp).sum()), mu.exunits_mem[plutus_mu].mean(), "{:,.0f}"),
        ("Plutus txs, mean steps", float((mn.exunits_steps[plutus_mn] * wp).sum()), mu.exunits_steps[plutus_mu].mean(), "{:,.0f}"),
        ("Plutus txs, script inputs (redeemers)", float((mn.n_script_inputs[plutus_mn] * wp).sum()), mu.n_redeemers[plutus_mu].mean(), "{:.2f}"),
        ("share with reference scripts", wshare(mn.n_ref_scripts > 0), (mu.n_ref_scripts > 0).mean(), "{:.3f}"),
        ("reference scripts, mean", wmean(mn.n_ref_scripts), mu.n_ref_scripts.mean(), "{:.2f}"),
        ("reference-script bytes, mean", wmean(mn.ref_script_bytes), mu.ref_script_bytes.mean(), "{:.0f}"),
        ("datum-only reference inputs, mean", wmean(mn.n_reference_inputs_datum_only), (mu.n_reference_inputs - mu.n_ref_scripts).mean(), "{:.3f}"),
    ]
    print(f"{'statistic':40} {'mainnet (weighted)':>20} {'on chain':>16}")
    for label, a, b, fmt in rows:
        print(f"{label:40} {fmt.format(a):>20} {fmt.format(b):>16}")
    print(f"\n{len(mu)} on-chain transactions; {len(mn)} shape-table rows")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
