# First-order Markov chain on per-bin transaction counts ("N following M").
#
# Usage (from the repository root; input from design/analysis/extract-blocks.sh):
#   python3 -I design/analysis/timing_markov.py design/analysis/data/blocks_596_668.tsv.gz
#
# Exploratory discovery code (❓🤖 SCRUTINY); results and interpretation are in
# journal/2026-11.md (2026-11-23). Seeded (numpy default_rng(1)) where it simulates.
#
# First-order Markov chain on transaction counts per fixed time bin. States = quantile
# classes of the (optionally hour-of-day-normalized) count; the count within a state is
# drawn from that state's empirical values. Simulated arrivals are uniform within each
# bin and included in the next real block; compare with the empirical series.
import sys, numpy as np, pandas as pd
rng=np.random.default_rng(1)
b=pd.read_csv(sys.argv[1],sep='\t'); s0=b.slot_no.min()
slots=(b.slot_no-s0).to_numpy(); cnt=b.tx_count.to_numpy(); L=slots.max()+1
SH=1596059091-4492800   # unix = slot + SH
def stats(arr,w=None):
    out=[]
    for T in (60,300,1800,3600,21600,86400):
        c=np.bincount(arr//T,weights=w,minlength=L//T+1)[:L//T]; out.append(c.var()/c.mean())
    h=pd.Series(np.bincount(arr//3600,weights=w,minlength=L//3600+1)[:L//3600])
    return out+[h.autocorr(1),h.autocorr(6),h.autocorr(24),h.autocorr(168)]
def chain(R,K,diurnal):
    nb=L//R+1; c=np.bincount(slots//R,weights=cnt,minlength=nb).astype(float)
    hour=(((np.arange(nb)*R+s0+SH)//3600)%24).astype(int)
    prof=np.ones(24)
    if diurnal:
        prof=np.array([c[hour==h].mean() for h in range(24)]); prof/=prof.mean()
    x=c/prof[hour]
    edges=np.unique(np.quantile(x,np.linspace(0,1,K+1))); k=len(edges)-1
    st=np.clip(np.searchsorted(edges,x,side='right')-1,0,k-1)
    P=np.zeros((k,k)); np.add.at(P,(st[:-1],st[1:]),1); P=(P+1e-12)/(P+1e-12).sum(1,keepdims=True)
    members=[x[st==i] for i in range(k)]
    cum=P.cumsum(1); s=np.empty(nb,int); s[0]=st[0]; u=rng.random(nb)
    for t in range(1,nb): s[t]=min(np.searchsorted(cum[s[t-1]],u[t]),k-1)
    xs=np.array([members[i][rng.integers(len(members[i]))] for i in s])
    n=np.maximum(np.rint(xs*prof[hour]),0).astype(np.int64)
    t=(np.repeat(np.arange(nb)*R,n)+rng.uniform(0,R,n.sum())).astype(np.int64); t=t[t<slots.max()]
    stored=k*k+k*21+(24 if diurnal else 0)
    return stats(slots[np.searchsorted(slots,t)]), stored, k
rows=[("empirical","—")+tuple(stats(slots,cnt))]
for R,K,d in [(300,32,False),(300,32,True),(60,32,True),(300,64,True),(900,32,True)]:
    st,stored,k=chain(R,K,d); rows.append((f"{R//60}min K={k}{' +hour-of-day' if d else ''}",f"~{stored:,}")+tuple(st))
cols=["model","stored","F1m","F5m","F30m","F1h","F6h","F1d","acf1h","acf6h","acf24h","acf168h"]
pd.set_option('display.width',240); print(pd.DataFrame(rows,columns=cols).round(2).to_string(index=False))
