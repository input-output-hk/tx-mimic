# Interpretable layered model adopted in design-history.md D10: mean rate x diurnal x
# log-OU layers [x episode]; fits layer sigmas by band-pass and calibrates their scale
# (source of the 1.7 constant in sql/timing.sql.in).
#
# Usage (from the repository root; input from design/analysis/extract-blocks.sh):
#   python3 -I design/analysis/timing_layers.py design/analysis/data/blocks_596_668.tsv.gz
#
# Exploratory discovery code (❓🤖 SCRUTINY); results and interpretation are in
# journal/2026-11.md (2026-11-23). Seeded (numpy default_rng(1)) where it simulates.
#
# Interpretable layered model: rate(t) = mean * diurnal(hour) * prod_k exp(OU_k(t)) [* episode].
# Each OU layer has timescale tau_k and stationary sd sigma_k of log-rate. Fit sigma_k from the
# empirical 5-min log-rate by band-pass smoothing (difference of moving averages), then
# simulate, add Poisson arrivals, include in next real block, compare.
import sys, numpy as np, pandas as pd
rng=np.random.default_rng(1)
b=pd.read_csv(sys.argv[1],sep='\t'); s0=b.slot_no.min()
slots=(b.slot_no-s0).to_numpy(); cnt=b.tx_count.to_numpy(); ep=b.epoch_no.to_numpy(); L=slots.max()+1
SH=1596059091-4492800; R=300; nb=L//R+1
c=np.bincount(slots//R,weights=cnt,minlength=nb).astype(float)
binep=np.full(nb,-1); binep[slots//R]=ep; binep=pd.Series(binep).replace(-1,np.nan).ffill().bfill().to_numpy()
hour=(((np.arange(nb)*R+s0+SH)//3600)%24).astype(int)
in660=binep==660
def stats(arr,w=None,mask_epoch=None):
    out=[]
    for T in (300,1800,3600,21600,86400,604800):
        cc=np.bincount(arr//T,weights=w,minlength=L//T+1)[:L//T]; out.append(cc.var()/cc.mean())
    h=pd.Series(np.bincount(arr//3600,weights=w,minlength=L//3600+1)[:L//3600])
    return out+[h.autocorr(1),h.autocorr(6),h.autocorr(24)]
# --- fit on non-660 bins
ok=~in660
prof=np.array([c[ok&(hour==h)].mean() for h in range(24)]); prof/=prof.mean()
y=np.log(c/prof[hour]+1.0); y[in660]=np.nan
ys=pd.Series(y).interpolate().to_numpy()
def ma(x,w): return pd.Series(x).rolling(w,center=True,min_periods=1).mean().to_numpy()
bands=[(1,12,"5min-1h",3600),(12,288,"1h-1d",4*3600),(288,2016,"1d-1w",2*86400),(2016,8640,"1w-1mo",10*86400)]
sig=[]
for lo,hi,name,tau in bands:
    comp=ma(ys,lo)-ma(ys,hi); sig.append(np.nanstd(comp[ok]))
print("fitted layers (timescale tau, sd of log-rate, typical x/÷ factor):")
for (lo,hi,name,tau),s in zip(bands,sig): print(f"  {name:8s} tau={tau/3600:6.1f} h  sigma={s:.3f}  x/÷{np.exp(s):.2f}")
print("  diurnal multipliers min/max: %.2f / %.2f (peak %dh UTC)" % (prof.min(),prof.max(),prof.argmax()))
mean_rate=c[ok].sum()/(ok.sum()*R); print(f"  mean_rate (excl. 660) = {mean_rate:.3f} tx/s")
def simulate(scale=1.0, episode=None):
    logr=np.zeros(nb)
    for (lo,hi,name,tau),s in zip(bands,sig):
        phi=np.exp(-R/tau); e=rng.normal(0,s*scale*np.sqrt(1-phi**2),nb); z=np.empty(nb); z[0]=rng.normal(0,s*scale)
        for t in range(1,nb): z[t]=phi*z[t-1]+e[t]
        logr+=z
    m=np.exp(logr); m/=m.mean()
    rate=mean_rate*prof[hour]*m
    if episode is not None: mult,dur_s,start=episode; i0=start//R; rate[i0:i0+dur_s//R]*=mult
    n=rng.poisson(rate*R)
    t=(np.repeat(np.arange(nb)*R,n)+rng.uniform(0,R,n.sum())).astype(np.int64); t=t[t<slots.max()]
    return slots[np.searchsorted(slots,t)]
rows=[]
rows.append(("empirical excl 660",)+tuple(stats(slots[ep!=660],cnt[ep!=660])))
rows.append(("pure Poisson (mean only)",)+tuple(stats(slots[np.searchsorted(slots,np.sort(rng.integers(0,slots.max(),int(mean_rate*L))))])))
rows.append(("mean + diurnal",)+tuple(stats(simulate(scale=0.0))))
rows.append(("mean + diurnal + 4 layers",)+tuple(stats(simulate())))
rows.append(("empirical incl 660",)+tuple(stats(slots,cnt)))
s660=int(slots[ep==660].min()); mult=c[in660].mean()/c[ok].mean()
print(f"  epoch 660 episode: x{mult:.1f} for 5 days")
rows.append(("... + episode x%.1f 5 days" % mult,)+tuple(stats(simulate(episode=(mult,5*86400,s660)))))
cols=["model","F5m","F30m","F1h","F6h","F1d","F1w","acf1h","acf6h","acf24h"]
pd.set_option('display.width',240); print(pd.DataFrame(rows,columns=cols).round(2).to_string(index=False))
print("\nmagnitude calibration (all sigmas scaled), excl 660:")
rows=[("empirical excl 660",)+tuple(stats(slots[ep!=660],cnt[ep!=660]))]
for sc in (1.3,1.5,1.7): rows.append((f"layers x{sc}",)+tuple(stats(simulate(scale=sc))))
print(pd.DataFrame(rows,columns=cols).round(2).to_string(index=False))
