# First look at the temporal structure of transaction inclusion: block fullness, Fano factors
# (variance/mean of counts) over windows from 1 minute to 1 day, variance-time slope (Hurst
# estimate), hourly autocorrelation, hour-of-day and day-of-week cycles, daily and per-epoch
# totals; with and without epoch 660.
#
# Usage (from the repository root; input from design/analysis/extract-blocks.sh):
#   python3 -I design/analysis/timing_explore.py design/analysis/data/blocks_596_668.tsv.gz
#
# Exploratory discovery code (❓🤖 SCRUTINY); results and interpretation are in
# journal/2026-11.md (2026-11-23). Seeded (numpy default_rng(1)) where it simulates.
#
import sys, numpy as np, pandas as pd
b = pd.read_csv(sys.argv[1], sep='\t')
SHELLEY_SLOT, SHELLEY_UNIX = 4492800, 1596059091   # mainnet: 1 s slots from the Shelley hard fork
b['t'] = pd.to_datetime(SHELLEY_UNIX + (b.slot_no - SHELLEY_SLOT), unit='s', utc=True)
MAXB = 90112
def report(d, label):
    print(f"\n=== {label}: {len(d):,} blocks, {d.tx_count.sum():,} txs, {d.tx_count.sum()/len(d):.2f} tx/block")
    full = d['size'] / MAXB
    print("block fullness: >=50%% %.2f%%  >=80%% %.2f%%  >=95%% %.2f%%" % tuple(100*(full>=x).mean() for x in (.5,.8,.95)))
    # Fano factor and variance-time slope of tx counts in windows of T seconds
    s0, s1 = d.slot_no.min(), d.slot_no.max()
    rows=[]
    for T in [60, 300, 1800, 3600, 6*3600, 86400]:
        bins = ((d.slot_no - s0)//T).astype(int)
        c = np.bincount(bins, weights=d.tx_count, minlength=(s1-s0)//T+1)[:-1]
        rows.append((T, c.mean(), c.var()/c.mean(), np.var(c/T)))
    for T,m,f,_ in rows: print(f"  T={T:>6}s mean={m:10.1f} Fano(var/mean)={f:10.1f}")
    Ts=np.log([r[0] for r in rows]); V=np.log([r[3] for r in rows])
    slope=np.polyfit(Ts[1:],V[1:],1)[0]
    print(f"  variance-time slope (T>=300s) = {slope:.2f}  (Poisson: -1; Hurst H = 1+slope/2 = {1+slope/2:.2f})")
    h = d.set_index('t').tx_count.resample('1h').sum()
    ac = lambda k: h.autocorr(k)
    print(f"  hourly autocorr lag1h={ac(1):.2f} lag24h={ac(24):.2f} lag168h={ac(168):.2f}")
    hod = h.groupby(h.index.hour).mean(); dow = h.groupby(h.index.dayofweek).mean()
    print(f"  hour-of-day (UTC) max/min ratio {hod.max()/hod.min():.2f} (peak {hod.idxmax()}h, trough {hod.idxmin()}h); day-of-week max/min {dow.max()/dow.min():.2f}")
    daily = d.set_index('t').tx_count.resample('1D').sum()
    print(f"  daily txs p5/p50/p95/max = {np.percentile(daily,5):.0f}/{np.median(daily):.0f}/{np.percentile(daily,95):.0f}/{daily.max():.0f}")
    q = d.groupby('epoch_no').tx_count.sum()
    print(f"  epoch txs min/median/max = {q.min():,}/{int(q.median()):,}/{q.max():,}; top epochs: {q.nlargest(4).to_dict()}")
report(b, "all epochs 596-668")
report(b[b.epoch_no!=660], "excluding epoch 660")
e = b[b.epoch_no==660]; full=e['size']/MAXB
print(f"\nepoch 660: blocks >=95% full: {100*(full>=.95).mean():.1f}%; tx/block p50 {e.tx_count.median():.0f} max {e.tx_count.max()}")
h=e.set_index('t').tx_count.resample('6h').sum(); print("epoch 660 txs per 6h:", h.to_list())
