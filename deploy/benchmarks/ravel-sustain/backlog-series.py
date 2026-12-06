#!/usr/bin/env python3
"""Turns the backlog poller's log into per-window figures.

usage: kubectl logs deploy/ravel-backlog | backlog-series.py START END [--hourly]

Each poller line is "<unix seconds> <ravel-cli maintain backlog --json>" or
"<unix seconds> ERROR <text>". For the window [START, END] (RFC 3339 UTC) it
prints one JSON object:

- durable rows: committed rows (on-time plus late, every hour) at the last
  poll at or before START and at the last poll at or before END, their
  difference and its rate over the polls' own time span (not the window's
  nominal length);
- compacted rows: superseded rows at the same two polls and their rate;
- per shard at END: eligible rows outstanding, the oldest eligible hour and
  its age;
- with --hourly, the same eligible and superseded figures at each poll
  nearest a whole hour plus 30 minutes, so successive hourly cycles compare
  at the same point.

Committed and superseded rows are taken as the maximum seen for each
(shard, hour) over all polls up to that time. The report counts only listed
commit records, so once a sweep deletes superseded L0 records an hour's
listed count falls; the running maximum keeps the rows a poll already saw.
A poll that errored is skipped and counted. Fewer than two good polls in the
window is a failure (exit 1), not an empty result.
"""
import json
import sys
from datetime import datetime, timezone


def epoch(s):
    return int(datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp())


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    hourly = "--hourly" in sys.argv
    if len(args) != 2:
        sys.exit(__doc__)
    t0, t1 = epoch(args[0]), epoch(args[1])
    polls, errors = [], 0
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        ts, _, rest = line.partition(" ")
        if rest.startswith("ERROR"):
            errors += 1
            continue
        try:
            polls.append((int(ts), json.loads(rest)))
        except ValueError:
            errors += 1
    polls.sort(key=lambda p: p[0])
    committed, superseded = {}, {}
    snaps = []
    for ts, rep in polls:
        for b in rep["buckets"]:
            key = (b["shard"], b["hour"])
            committed[key] = max(committed.get(key, 0), b["committed_rows"] + b["late_rows"])
            superseded[key] = max(superseded.get(key, 0), b["superseded_rows"])
        snaps.append((ts, sum(committed.values()), sum(superseded.values()), rep))
    before = [s for s in snaps if s[0] <= t0]
    upto = [s for s in snaps if s[0] <= t1]
    if not before or not upto or upto[-1][0] <= before[-1][0]:
        sys.exit("backlog-series: fewer than two good polls bound the window")
    a, b = before[-1], upto[-1]
    span = b[0] - a[0]
    out = {
        "window": {"start": args[0], "end": args[1]},
        "polls": {"first": a[0], "last": b[0], "span_s": span, "errors_total": errors},
        "durable_rows_added": b[1] - a[1],
        "durable_rate": (b[1] - a[1]) / span,
        "compacted_rows_added": b[2] - a[2],
        "compacted_rate": (b[2] - a[2]) / span,
        "shards_at_end": b[3]["shards"],
        "totals_at_end": b[3]["totals"],
        "poller_requests_at_end": b[3]["requests"],
    }
    if hourly:
        marks = []
        h = (a[0] // 3600) * 3600 + 1800
        while h <= b[0]:
            near = min(snaps, key=lambda s: abs(s[0] - h))
            if abs(near[0] - h) <= 300:
                marks.append({
                    "at": datetime.fromtimestamp(h, timezone.utc).strftime("%H:%MZ"),
                    "poll": near[0],
                    "eligible_outstanding_rows": near[3]["totals"]["eligible_outstanding_rows"],
                    "superseded_rows_cum": near[2],
                    "shards": near[3]["shards"],
                })
            h += 3600
        out["hourly"] = marks
    print(json.dumps(out, indent=1, sort_keys=True))


main()
