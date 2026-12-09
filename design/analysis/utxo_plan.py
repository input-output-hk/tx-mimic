# Pre-run UTxO planning experiment: how much up-front funding does a run need, and how much
# does planning (routing outputs to future demand) reduce it?
#
# Sample N transactions from the shape table (seeded), give them Poisson arrival times over
# T seconds, then plan greedily in time order. Each input is taken from an earlier output
# that is at least LAG seconds old (oldest first), or else from a new pre-run funding source.
# There is no replenishment during the run: every shortfall becomes a source funded before
# t = 0 (in setup transactions of at most 200 outputs, as in txflow).
#
# UTxO kinds: "plain" (key-locked ADA), "token" (carries synthetic assets), "script"
# (locked at a burner/always-succeeds validator). Demand per transaction:
#   script inputs = n_script_inputs; one token input if it has asset outputs and does not
#   mint; the remaining inputs are plain.
# Supply per transaction: n_outputs_with_assets outputs are token outputs; one output is
# change (plain); the remaining outputs are "flexible". Routing policy for flexible outputs:
#   naive:     all plain
#   lookahead: to whichever kind has the largest shortfall (demand by later transactions
#              within HORIZON seconds, minus stock already available or pending)
#   mainnet-routing: outputs go where mainnet sent them (schema v2 n_outputs_script_address
#              script-locked, carrying assets first; remaining asset outputs token; rest
#              plain); demand as in lookahead+assets
#   lookahead+assets: as lookahead, and asset outputs may also be script-locked (as on
#              mainnet, where script outputs often carry tokens), and a transaction with a
#              script input takes its tokens from it instead of needing a token input
# Reference inputs are read-only and never consumed, so they are excluded here.
#
# Usage: python3 -I design/analysis/utxo_plan.py data/poc/tx_shape.tsv.gz
# Exploratory discovery code (❓🤖 SCRUTINY); results in journal/2026-11.md (2026-11-23).

import sys, collections, numpy as np, pandas as pd

t = pd.read_csv(sys.argv[1], sep='\t')
KINDS = ("plain", "token", "script")

def demand(r, refined):
    s = int(r.n_script_inputs)
    # refined: a script input can supply the tokens (script outputs often carry assets)
    need_token = r.n_outputs_with_assets > 0 and r.n_mint_entries == 0 and not (refined and s > 0)
    k = 1 if (need_token and r.n_inputs - s >= 1) else 0
    return {"script": s, "token": k, "plain": max(int(r.n_inputs) - s - k, 0)}

def plan(N, T, lag, policy, seed=1, horizon=600.0):
    refined = policy in ("lookahead+assets", "mainnet-routing")
    rng = np.random.default_rng(seed)
    rows = t.sample(n=N, replace=True, weights=t.weight, random_state=seed).reset_index(drop=True)
    times = np.sort(rng.uniform(0, T, N))
    dem = [demand(r, refined) for r in rows.itertuples()]
    stock = {k: collections.deque() for k in KINDS}   # (ready_time) of available outputs, oldest first
    sources = collections.Counter(); chained = 0; depth = np.zeros(N, int); producer_depth = {k: collections.deque() for k in KINDS}
    # future demand over a sliding horizon, maintained with a moving pointer
    fut = collections.Counter(); j = 0
    for i in range(N):
        ti = times[i]
        while j < N and times[j] <= ti + horizon:
            for k in KINDS: fut[k] += dem[j][k]
            j += 1
        for k in KINDS: fut[k] -= dem[i][k]
        d = 0
        for k in KINDS:
            for _ in range(dem[i][k]):
                if stock[k] and stock[k][0] <= ti - lag:
                    stock[k].popleft(); d = max(d, producer_depth[k].popleft() + 1); chained += 1
                else:
                    sources[k] += 1
        depth[i] = d
        r = rows.iloc[i]
        if policy == "mainnet-routing":   # schema v2: route by n_outputs_script_address
            n_scr = int(r.n_outputs_script_address)
            n_tok = max(int(r.n_outputs_with_assets) - n_scr, 0)   # assets ride on script outputs first
            outs = collections.Counter(script=n_scr, token=n_tok, plain=max(int(r.n_outputs) - n_scr - n_tok, 0))
            for k, n in outs.items():
                for _ in range(n):
                    stock[k].append(ti); producer_depth[k].append(d)
            continue
        outs = collections.Counter(plain=1)
        n_tok = int(r.n_outputs_with_assets)
        flex = max(int(r.n_outputs) - n_tok - 1, 0)
        for _ in range(n_tok):   # asset outputs: token pool, or (refined) script-locked with assets
            if refined and fut["script"] - len(stock["script"]) > fut["token"] - len(stock["token"]):
                outs["script"] += 1
            else:
                outs["token"] += 1
        for _ in range(flex):
            if policy == "naive":
                k = "plain"
            else:
                short = {k: fut[k] - len(stock[k]) for k in KINDS}
                k = max(short, key=short.get)
            outs[k] += 1
        for k, n in outs.items():
            for _ in range(n):
                stock[k].append(ti); producer_depth[k].append(d)
    total_in = sum(sum(x.values()) for x in dem)
    src = sum(sources.values())
    return dict(N=N, T_h=T/3600, lag_s=lag, policy=policy, inputs=total_in,
                sources=src, pct_from_sources=round(100*src/total_in, 1),
                funding_txs=-(-src // 200), src_plain=sources["plain"], src_token=sources["token"],
                src_script=sources["script"], depth_p50=int(np.median(depth)), depth_max=int(depth.max()),
                leftover=sum(len(s) for s in stock.values()))

rows = []
for N, T in [(10_000, 3600), (100_000, 86400)]:
    for lag in (0, 60, 600):
        for policy in ("naive", "lookahead", "lookahead+assets", "mainnet-routing"):
            rows.append(plan(N, T, lag, policy))
pd.set_option('display.width', 240)
print(pd.DataFrame(rows).to_string(index=False))
