# How coarse can an empirical rate series be? Simulates Poisson arrivals from binned counts at
# R = 5 min .. 1 day and compares burstiness with the real inclusion series.
#
# Usage (from the repository root; input from design/analysis/extract-blocks.sh):
#   python3 -I design/analysis/timing_resolution.py design/analysis/data/blocks_596_668.tsv.gz
#
# Exploratory discovery code (❓🤖 SCRUTINY); results and interpretation are in
# journal/2026-11.md (2026-11-23). Seeded (numpy default_rng(1)) where it simulates.
#
# For each candidate rate resolution R: rate = empirical tx count per R-bin; simulate
# Poisson arrivals uniform within each bin; include each tx in the next real block;
# compare Fano factors and hourly ACF of simulated inclusion vs empirical.
import sys, numpy as np, pandas as pd
rng = np.random.default_rng(1)
b = pd.read_csv(sys.argv[1], sep='\t')
s0 = b.slot_no.min(); slots = (b.slot_no - s0).to_numpy(); cnt = b.tx_count.to_numpy(); L = slots.max()+1
def stats(arr_slots, weights=None):
    out=[]
    for T in (60, 300, 1800, 3600, 21600, 86400):
        c = np.bincount(arr_slots//T, weights=weights, minlength=L//T+1)[:L//T]
        out.append(c.var()/c.mean())
    h = pd.Series(np.bincount(arr_slots//3600, weights=weights, minlength=L//3600+1)[:L//3600])
    return out + [h.autocorr(1), h.autocorr(6), h.autocorr(24)]
emp = stats(slots, cnt)
rows=[("empirical", None)+tuple(emp)]
for R in (300, 900, 3600, 21600, 86400):
    nb = L//R+1
    per_bin = np.bincount(slots//R, weights=cnt, minlength=nb)
    n = rng.poisson(per_bin)
    t = (np.repeat(np.arange(nb)*R, n) + rng.uniform(0, R, n.sum())).astype(np.int64)
    t = t[t < slots.max()]
    inc = slots[np.searchsorted(slots, t, side='left')]   # next real block at or after arrival
    rows.append((f"R={R//60}min", nb) + tuple(stats(inc)))
cols=["model","rows","F1m","F5m","F30m","F1h","F6h","F1d","acf1h","acf6h","acf24h"]
pd.set_option('display.width',200); print(pd.DataFrame(rows, columns=cols).round(2).to_string(index=False))
