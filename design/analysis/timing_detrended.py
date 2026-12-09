# Burstiness left after removing the 7-day trend and the hour-of-day profile (epoch 660
# excluded): detrended hourly autocorrelation and Fano factors at 1 h to 96 h. Basis for the
# conclusion that the series is multi-scale but not long-range dependent beyond about a day.
#
# Usage (from the repository root; input from design/analysis/extract-blocks.sh):
#   python3 -I design/analysis/timing_detrended.py design/analysis/data/blocks_596_668.tsv.gz
#
# Exploratory discovery code (❓🤖 SCRUTINY); results and interpretation are in
# journal/2026-11.md (2026-11-23). Seeded (numpy default_rng(1)) where it simulates.
#
import sys, numpy as np, pandas as pd
b = pd.read_csv(sys.argv[1], sep='\t'); b=b[b.epoch_no!=660]
b['t']=pd.to_datetime(1596059091+(b.slot_no-4492800),unit='s',utc=True)
h=b.set_index('t').tx_count.resample('1h').sum()
# remove trend (7-day rolling mean) and hour-of-day profile, then measure what burstiness remains
trend=h.rolling(24*7,center=True,min_periods=24).mean()
hod=(h/trend).groupby(h.index.hour).transform('mean')
r=(h/(trend*hod)).dropna()
for k in (1,6,24,168): print(f"detrended hourly autocorr lag {k}h: {r.autocorr(k):.2f}")
x=(h/(trend*hod)*h.mean()).dropna().values
for m in (1,6,24,96):
    n=len(x)//m; c=x[:n*m].reshape(n,m).sum(1); print(f"detrended Fano at {m}h: {c.var()/c.mean():.0f}")
