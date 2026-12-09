"""When can a run start so that all of it falls inside a quiet window?

Usage: python3 -I scripts/quiet_window.py SPEC NOW_EPOCH_S NEEDED_S

SPEC describes a repeating cycle of other load on the network, in UTC, as
PERIOD@START-END: the quiet part of each cycle, as offsets from the cycle's
start, where cycles start at 00:00 UTC. John's load on Musashi (2026-11, 2 h on
from every UTC hour divisible by 4, then quiet from about 2 h 05 min) is
"4h@02:05-04:00". Several windows may be given, separated by commas
("4h@02:05-04:00,24h@...").

Prints one line:
  fits                         the run, started now, ends inside a quiet window
  wait SECONDS HH:MMZ          the earliest start, at least SECONDS from now
  never                        no window is long enough for NEEDED_S
Exit status 0 for "fits", 1 otherwise; 2 for a bad SPEC.

Called by scripts/run-batch.sh (QUIET_WINDOWS, WAIT_FOR_QUIET; design/design-history.md D26).
"""

import re
import sys
import time


def seconds(text):
    """'4h', '90m', '300s', '02:05' (hours:minutes) or a bare number of seconds."""
    m = re.fullmatch(r"(\d+):(\d\d)", text)
    if m:
        return int(m[1]) * 3600 + int(m[2]) * 60
    m = re.fullmatch(r"(\d+)([hms]?)", text)
    if not m:
        raise ValueError(f"not a duration: {text!r}")
    return int(m[1]) * {"h": 3600, "m": 60, "s": 1, "": 1}[m[2]]


def windows(spec):
    for part in spec.split(","):
        m = re.fullmatch(r"\s*([^@\s]+)@([^-\s]+)-([^\s]+)\s*", part)
        if not m:
            raise ValueError(f"not PERIOD@START-END: {part!r}")
        period, start, end = (seconds(x) for x in m.groups())
        if not (0 <= start < end <= period):
            raise ValueError(f"need 0 <= START < END <= PERIOD: {part!r}")
        yield period, start, end


def earliest(spec, now, needed):
    """The earliest start time >= now with [start, start + needed] inside a quiet window."""
    best = None
    for period, start, end in windows(spec):
        if end - start < needed:
            continue
        base = now - now % period
        for cycle in (base - period, base, base + period):
            lo, hi = cycle + start, cycle + end - needed
            if hi < now:
                continue
            t = max(lo, now)
            if best is None or t < best:
                best = t
    return best


def main(argv):
    if len(argv) != 4:
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    spec, now, needed = argv[1], int(argv[2]), seconds(argv[3])
    try:
        t = earliest(spec, now, needed)
    except ValueError as e:
        print(f"QUIET_WINDOWS: {e}", file=sys.stderr)
        return 2
    if t is None:
        print("never")
        return 1
    if t <= now:
        print("fits")
        return 0
    print(f"wait {t - now} {time.strftime('%H:%MZ', time.gmtime(t))}")
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
