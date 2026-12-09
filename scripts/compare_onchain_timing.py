"""Compare a run's planned, submitted and on-chain timing (scripts/onchain-timing.sh).

Usage: python3 -I scripts/compare_onchain_timing.py T0_UTC SUBMISSIONS.tsv INCLUSION.tsv BLOCKS.tsv [MAINNET_BLOCKS.tsv.gz]

T0_UTC is the submitter's time 0 (the "schedule started at" line). SUBMISSIONS
is the run's log/submissions.tsv (offsets in ms from time 0); INCLUSION and
BLOCKS are the db-sync extracts. MAINNET_BLOCKS, optional, is the per-block
series from design/analysis/extract-blocks.sh, used only for the block-gap reference.

Only workload transactions (names starting with `t`) are compared. Four series
of the same transactions: scheduled (the plan's release times), submitted (when
the submitter first called the node), next block (the first block at or after
the scheduled time, the quantization blocks alone would impose) and included
(block time, whole seconds).
The plan itself is checked against mainnet by `tx-mimic check`; this script
measures what the submitter and the chain do to it.
"""

import sys

import numpy as np
import pandas as pd

GAP_LONG_S = 45      # a "long" gap between blocks, from the 2026-11-24 observations
EB_MAX_BYTES = 200   # ranking blocks that certify an endorser block are about 75 bytes


def q(x, p):
    return float(np.quantile(x, p)) if len(x) else float("nan")


def main(t0_utc, subs_path, incl_path, blocks_path, mainnet_path=None):
    t0 = pd.Timestamp(t0_utc).value // 1_000_000  # ms since the Unix epoch
    subs = pd.read_csv(subs_path, sep="\t")
    incl = pd.read_csv(incl_path, sep="\t")
    blocks = pd.read_csv(blocks_path, sep="\t")

    w = subs[subs.name.str.startswith("t")].merge(incl, on="tx_id", how="left")
    n_all = len(w)
    w = w[w.block_ms.notna()].copy()
    w["sched_s"] = w.scheduled_ms / 1000
    w["sub_s"] = w.first_ms / 1000
    w["incl_s"] = (w.block_ms - t0) / 1000
    print(f"workload: {n_all} transactions, {len(w)} on chain; time 0 {t0_utc}\n")

    # 1. Delays.
    rows = [
        ("submission lag (submitted - scheduled)", w.sub_s - w.sched_s),
        ("inclusion after submission", w.incl_s - w.sub_s),
        ("inclusion after schedule", w.incl_s - w.sched_s),
    ]
    print(f"{'delay, seconds':42} {'p50':>7} {'p90':>7} {'p99':>7} {'max':>7}")
    for label, d in rows:
        print(f"{label:42} {q(d, .5):7.1f} {q(d, .9):7.1f} {q(d, .99):7.1f} {d.max():7.1f}")
    late = (w.sub_s - w.sched_s) > 5
    print(f"submitted more than 5 s late: {late.sum()} ({late.mean():.1%})\n")

    # 2. Count series. Included is shifted back by the median inclusion delay so
    #    that the three series line up; Fano factor = variance / mean of counts.
    #    "next block" puts each transaction in the first block at or after its
    #    scheduled time: the quantization that blocks alone impose.
    shift = q(w.incl_s - w.sched_s, .5)
    span = w.sched_s.max()
    bms = np.sort(blocks.block_ms.to_numpy())
    nxt = np.searchsorted(bms, t0 + w.scheduled_ms.to_numpy())
    next_s = np.where(nxt < len(bms), (bms[np.minimum(nxt, len(bms) - 1)] - t0) / 1000, np.nan)
    series = {"scheduled": w.sched_s, "submitted": w.sub_s, "next block": pd.Series(next_s).dropna(), "included": w.incl_s - shift}
    print(f"count series over 0..{span:.0f} s (included shifted back {shift:.0f} s, the median delay)")
    print(f"{'window':>8} {'statistic':24} " + " ".join(f"{k:>11}" for k in series))
    for win in (10, 60, 300):
        edges = np.arange(0, span + win, win)
        counts = {k: np.histogram(v, edges)[0] for k, v in series.items()}
        fano = {k: c.var() / c.mean() for k, c in counts.items()}
        cv = {k: c.std() / c.mean() for k, c in counts.items()}
        ac1 = {k: float(np.corrcoef(c[:-1], c[1:])[0, 1]) for k, c in counts.items()}
        cor = {k: float(np.corrcoef(counts["scheduled"], c)[0, 1]) for k, c in counts.items()}
        for name, stat in (("Fano factor", fano), ("CV", cv), ("lag-1 autocorrelation", ac1), ("correlation w/ scheduled", cor)):
            print(f"{win:>6} s {name:24} " + " ".join(f"{stat[k]:11.3f}" for k in series))
    print()

    # 3. Blocks over the workload's inclusion span.
    lo, hi = w.block_ms.min(), w.block_ms.max()
    b = blocks.sort_values("slot_no").copy()
    b["gap_s"] = b.slot_no.diff()
    ours = w.groupby("block_no").size().rename("ours")
    b = b.merge(ours, left_on="block_no", right_index=True, how="left").fillna({"ours": 0})
    span_b = b[(b.block_ms >= lo) & (b.block_ms <= hi)]
    gaps = span_b.gap_s.dropna()
    print(f"blocks while the workload was being included: {len(span_b)} over {(hi - lo) / 60000:.1f} min")
    print(f"{'gap between blocks, s':28} {'p50':>6} {'p90':>6} {'p99':>6} {'max':>6} {'share >' + str(GAP_LONG_S) + ' s':>12}")
    print(f"{'this run (Musashi)':28} {q(gaps, .5):6.0f} {q(gaps, .9):6.0f} {q(gaps, .99):6.0f} {gaps.max():6.0f} {(gaps > GAP_LONG_S).mean():12.3f}")
    if mainnet_path:
        m = pd.read_csv(mainnet_path, sep="\t").sort_values("slot_no")
        mg = m.slot_no.diff().dropna()
        print(f"{'mainnet (epochs in file)':28} {q(mg, .5):6.0f} {q(mg, .9):6.0f} {q(mg, .99):6.0f} {mg.max():6.0f} {(mg > GAP_LONG_S).mean():12.3f}")
    with_ours = span_b[span_b.ours > 0]
    print(f"\nworkload transactions per block holding any: mean {with_ours.ours.mean():.1f}, p50 {q(with_ours.ours, .5):.0f}, p90 {q(with_ours.ours, .9):.0f}, max {with_ours.ours.max():.0f} ({len(with_ours)} blocks)")
    after_long = span_b.gap_s > GAP_LONG_S
    print(f"share of workload in blocks after a gap > {GAP_LONG_S} s: {span_b.ours[after_long].sum() / len(w):.3f} (those blocks: {after_long.mean():.3f} of blocks)")
    eb = span_b["size"] <= EB_MAX_BYTES
    print(f"share of workload in endorser-block certificates (blocks <= {EB_MAX_BYTES} bytes): {span_b.ours[eb].sum() / len(w):.3f} ({eb.sum()} such blocks)")
    print(f"share of all transactions in these blocks that are this run's workload: {span_b.ours.sum() / span_b.tx_count.sum():.3f}")


if __name__ == "__main__":
    main(*sys.argv[1:6])
