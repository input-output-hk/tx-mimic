# Empirical Haar-cascade timing model (in the spirit of Riedi et al.'s Multifractal Wavelet
# Model), compared with plain binned rate series.
#
# Usage (from the repository root; input from design/analysis/extract-blocks.sh):
#   python3 -I design/analysis/timing_cascade.py design/analysis/data/blocks_596_668.tsv.gz
#
# Exploratory discovery code (❓🤖 SCRUTINY); results and interpretation are in
# journal/2026-11.md (2026-11-23). Seeded (numpy default_rng(1)) where it simulates.
#
# Empirical Haar-cascade test. Base bins of 2^K s kept literally; below that, each level
# splits a parent count with a multiplier drawn from that level's empirical distribution
# of left-child fractions (stored as 101 quantiles). Poisson arrivals at the finest level,
# then inclusion in the next real block. Compare Fano/ACF with empirical and plain R-bins.
import sys, numpy as np, pandas as pd
rng = np.random.default_rng(1)
b = pd.read_csv(sys.argv[1], sep='\t')
s0=b.slot_no.min(); slots=(b.slot_no-s0).to_numpy(); cnt=b.tx_count.to_numpy(); L=slots.max()+1
def stats(arr, w=None):
    out=[]
    for T in (60,300,1800,3600,21600,86400):
        c=np.bincount(arr//T,weights=w,minlength=L//T+1)[:L//T]; out.append(c.var()/c.mean())
    h=pd.Series(np.bincount(arr//3600,weights=w,minlength=L//3600+1)[:L//3600])
    return out+[h.autocorr(1),h.autocorr(6),h.autocorr(24)]
def simulate(rate_bins, R):
    n=rng.poisson(rate_bins); nb=len(rate_bins)
    t=(np.repeat(np.arange(nb)*R,n)+rng.uniform(0,R,n.sum())).astype(np.int64); t=t[t<slots.max()]
    return slots[np.searchsorted(slots,t)]
K=12; base=2**K
rows=[("empirical",None)+tuple(stats(slots,cnt))]
for fine_exp in (8, 6):                      # finest level 256 s or 64 s
    fine=2**fine_exp; nf=L//fine+1
    cf=np.bincount(slots//fine,weights=cnt,minlength=nf).astype(float)
    nlev=K-fine_exp; Q=[]
    # empirical split-fraction quantiles per level (parents with >0 count)
    c=cf.copy()
    levels=[]
    for _ in range(nlev):
        m=len(c)//2; left=c[0:2*m:2]; right=c[1:2*m:2]; par=left+right
        f=left[par>0]/par[par>0]; levels.append(np.quantile(f,np.linspace(0,1,101))); c=par
    levels=levels[::-1]                       # from coarse to fine
    nbase=len(c); coarse=c
    x=coarse
    for q in levels:
        u=rng.uniform(0,100,len(x)); i=np.floor(u).astype(int); fr=q[i]+(u-i)*(q[np.minimum(i+1,100)]-q[i])
        x=np.column_stack([x*fr,x*(1-fr)]).ravel()
    rows.append((f"cascade {base}s->{fine}s", f"{nbase}+{nlev}x101")+tuple(stats(simulate(x,fine))))
for R in (900,3600):
    nb=L//R+1; rows.append((f"plain R={R//60}min",nb)+tuple(stats(simulate(np.bincount(slots//R,weights=cnt,minlength=nb),R))))
cols=["model","stored","F1m","F5m","F30m","F1h","F6h","F1d","acf1h","acf6h","acf24h"]
pd.set_option('display.width',220); print(pd.DataFrame(rows,columns=cols).round(2).to_string(index=False))
