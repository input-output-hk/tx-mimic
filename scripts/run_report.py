"""A run's timing report from its own logs, without db-sync (design/design-history.md D26).

Usage: python3 -I scripts/run_report.py RUN_DIR SYSTEM_START [--late-ms N] [--summary]

RUN_DIR is a scripts/run-batch.sh run directory. SYSTEM_START is the network's
Shelley-genesis systemStart (ISO 8601, e.g. 2026-10-18T00:00:00Z); Musashi's
slots are 1 s from it (checked 2026-12-02: slot 3943340 = 15:22:20Z that day).

Reads, as present:
  log/submissions.tsv   every submitter: scheduled and first-send offsets (ms from time 0)
  log/events.jsonl      txflow replay: time 0 ("start"), mempool samples, timeouts,
                        resends, and each transaction's on-chain slot ("outcome")
  log/mempool.tsv       run-batch's census (`txflow mempool --manifest`): our and
                        other transactions in the node's mempool, by bytes
Writes RUN_DIR/report.txt (printed) and RUN_DIR/report-windows.tsv (one row per
5-minute window of scheduled time). With --summary, prints only the three
summary.txt lines (late, included, mempool).

Workload transactions are those named t*; "late" means first sent more than
--late-ms (default 10000) after the scheduled time. Inclusion latency is the
included block's slot time minus the first send, so it has 1-s resolution and
counts the wait in the submitter as well as on the node.
What this cannot see without db-sync: block sizes and gaps, and whether a
transaction came in a ranking block or through an endorser-block certificate
(scripts/onchain-timing.sh, optional).
"""

import csv
import json
import os
import sys
from datetime import datetime, timezone

WINDOW_MS = 300_000


def iso_ms(text):
    return int(datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp() * 1000)


def utc(ms):
    return datetime.fromtimestamp(ms / 1000, timezone.utc)


def hhmm(ms):
    return utc(ms).strftime("%H:%M")


def pct(values, p):
    if not values:
        return None
    v = sorted(values)
    return v[min(len(v) - 1, int(p * len(v)))]


def sec(ms):
    return "-" if ms is None else f"{ms / 1000:.1f}"


def main(argv):
    args = [a for a in argv[1:] if not a.startswith("--")]
    opts = argv[1:]
    if len(args) < 2:
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    run, system_start = args[0].rstrip("/"), iso_ms(args[1])
    late_ms = 10_000
    if "--late-ms" in opts:
        late_ms = int(opts[opts.index("--late-ms") + 1])
    summary_only = "--summary" in opts
    log = os.path.join(run, "log")

    # Time 0: txflow's start event, else run-batch.log's "schedule started at".
    t0 = None
    events = []
    if os.path.exists(os.path.join(log, "events.jsonl")):
        with open(os.path.join(log, "events.jsonl")) as f:
            events = [json.loads(line) for line in f if line.strip()]
        t0 = next((iso_ms(e["utc"]) for e in events if e["event"] == "start"), None)
    if t0 is None:
        with open(os.path.join(run, "run-batch.log")) as f:
            for line in f:
                if line.startswith("schedule started at "):
                    t0 = iso_ms(line.split()[3])
    if t0 is None:
        print(f"{run}: no time 0 (no txflow start event or 'schedule started at' line)", file=sys.stderr)
        return 1

    with open(os.path.join(log, "submissions.tsv")) as f:
        subs = [r for r in csv.DictReader(f, delimiter="\t") if r["name"].startswith("t")]
    # A transaction txflow never sent (skipped, or the replay stopped) has no
    # first_ms; older logs wrote 0, which no workload send can have (the
    # workload starts a lead after time 0). Such rows count as unsent, not as
    # on-time sends.
    sent = [r for r in subs if r["first_ms"] not in ("", "0")]
    unsent = {r["name"] for r in subs} - {r["name"] for r in sent}
    lag = {r["name"]: int(r["first_ms"]) - int(r["scheduled_ms"]) for r in sent}
    sched = {r["name"]: int(r["scheduled_ms"]) for r in subs}
    first = {r["name"]: int(r["first_ms"]) for r in sent}

    slot = {e["tx"]: e["on_chain_slot"] for e in events
            if e["event"] == "outcome" and e.get("on_chain_slot") is not None}
    incl = {n: system_start + slot[n] * 1000 - t0 - first[n] for n in first if n in slot}

    mempool = [(e["t_ms"], e["size_bytes"] / e["capacity_bytes"], e["txs"])
               for e in events if e["event"] == "mempool" and e.get("capacity_bytes")]
    census = []
    if os.path.exists(os.path.join(log, "mempool.tsv")):
        with open(os.path.join(log, "mempool.tsv")) as f:
            for r in csv.DictReader(f, delimiter="\t"):
                if r.get("ours_bytes") is None:
                    continue
                cap = int(r["capacity_bytes"]) or 1
                census.append((int(r["utc_ms"]) - t0, int(r["size_bytes"]) / cap,
                               int(r["ours_bytes"]) / cap, (int(r["size_bytes"]) - int(r["ours_bytes"])) / cap))
    timeouts = sum(e["event"] == "timeout" for e in events)
    resends = sum(e["event"] == "resend" for e in events)

    n = len(lag)
    late = [k for k, v in lag.items() if v > late_ms]
    lags = list(lag.values())
    lines = []
    late_line = f"late:       {len(late)} of {n} workload sends ({100 * len(late) / max(n, 1):.1f}%) more than {late_ms / 1000:g} s late"
    if late:
        late_line += f", the first scheduled at {hhmm(t0 + min(sched[k] for k in late))}Z"
    if unsent:
        late_line += f"; {len(unsent)} workload transactions never sent"
    lines.append(late_line)
    if incl:
        v = list(incl.values())
        lines.append(f"included:   {len(v)} workload transactions; from first send p50 {sec(pct(v, .5))} s, p90 {sec(pct(v, .9))} s, p99 {sec(pct(v, .99))} s, max {sec(max(v))} s (slot times)")
    else:
        lines.append("included:   no on-chain slots in the log (SUBMITTER=cli); see inclusion.txt")
    fills = census or mempool
    if fills:
        full_s = 0
        if mempool:
            # Seconds at >= 90% fill, from txflow's samples (each holds until the next).
            for (t, f_, _), (t2, _, _) in zip(mempool, mempool[1:]):
                if f_ >= 0.9:
                    full_s += (t2 - t) / 1000
        m = f"mempool:    max {100 * max(x[1] for x in fills):.0f}% full"
        if mempool:
            m += f", {full_s / 60:.0f} min at 90% or more"
        if census:
            m += f"; others' transactions up to {100 * max(x[3] for x in census):.0f}% of capacity, ours up to {100 * max(x[2] for x in census):.0f}% (census)"
        lines.append(m)
    else:
        lines.append("mempool:    not sampled")

    if summary_only:
        print("\n".join(lines))
        return 0

    # Per window of scheduled time.
    rows = []
    last = max(sched.values(), default=0)
    for w in range(0, last // WINDOW_MS + 1):
        lo, hi = w * WINDOW_MS, (w + 1) * WINDOW_MS
        names = [k for k, s in sched.items() if lo <= s < hi]
        if not names:
            continue
        lw = [lag[k] for k in names if k in lag]
        iw = [incl[k] for k in names if k in incl]
        mw = [x for x in (census or mempool) if lo <= x[0] < hi]
        cw = [x for x in census if lo <= x[0] < hi]
        rows.append({
            "window_utc": hhmm(t0 + lo),
            "sends": len(lw),
            "unsent": len(names) - len(lw),
            "lag_p50_s": sec(pct(lw, .5)), "lag_p99_s": sec(pct(lw, .99)), "lag_max_s": sec(max(lw, default=None)),
            "late": sum(x > late_ms for x in lw),
            "incl_p50_s": sec(pct(iw, .5)), "incl_p99_s": sec(pct(iw, .99)),
            "mempool_max_pct": f"{100 * max(x[1] for x in mw):.0f}" if mw else "-",
            "others_max_pct": f"{100 * max(x[3] for x in cw):.0f}" if cw else "-",
        })
    with open(os.path.join(run, "report-windows.tsv"), "w", newline="") as f:
        if rows:
            w_ = csv.DictWriter(f, fieldnames=list(rows[0]), delimiter="\t")
            w_.writeheader()
            w_.writerows(rows)

    out = [f"run:        {run}; time 0 {utc(t0).strftime('%Y-%m-%dT%H:%M:%S.%f')[:-3]}Z",
           f"sends:      {n} workload{f' ({len(unsent)} never sent)' if unsent else ''}; lag p50 {sec(pct(lags, .5))} s, p90 {sec(pct(lags, .9))} s, p99 {sec(pct(lags, .99))} s, max {sec(max(lags, default=None))} s; {timeouts} reply timeouts, {resends} resends"]
    out += lines
    out.append("")
    out.append("By 5-minute window of scheduled time (UTC); lag and inclusion in seconds, mempool in % of capacity:")
    if rows:
        cols = list(rows[0])
        width = {c: max(len(c), *(len(str(r[c])) for r in rows)) for c in cols}
        out.append("  ".join(c.rjust(width[c]) for c in cols))
        out += ["  ".join(str(r[c]).rjust(width[c]) for c in cols) for r in rows]
    text = "\n".join(out) + "\n"
    with open(os.path.join(run, "report.txt"), "w") as f:
        f.write(text)
    sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
