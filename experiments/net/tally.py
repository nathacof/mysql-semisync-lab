"""Counts what the clients were told. The lab's lost-write numbers come from here.

Every client writes one line to DIR/acks.N when the server answers OK: key, the second it was answered, and
how many microseconds it waited. A client that is cut off in the middle of a line was not told anything.
DIR/bigacks has the same for large transactions. They count as answered, but not in the rates.

tally.py DIR count FROM TO      commits answered between two moments
tally.py DIR rate FROM TO       the same, per second
tally.py DIR pause FROM TO      the longest time without any answer, in seconds
tally.py DIR latency FROM TO    count, median and 99th percentile of the wait, in milliseconds
tally.py DIR missing HELD       answered writes that are not in the file HELD, and how many were answered
"""
import glob
import sys


def read(lines):
    out = []
    for line in lines:
        f = line.split("\t")
        if len(f) == 3 and line.endswith("\n"):
            out.append((f[0], float(f[1]), int(f[2])))
    return out


def within(acks, start, end):
    return [a for a in acks if start <= a[1] < end]


def pause(acks, start, end):
    times = [start] + sorted(a[1] for a in within(acks, start, end)) + [end]
    return max(b - a for a, b in zip(times, times[1:]))


def percentile(values, part):
    values = sorted(values)
    return values[max(int(len(values) * part) - 1, 0)] if values else 0


def median(values):
    values = sorted(values)
    return values[(len(values) - 1) // 2] if values else 0


def missing(acks, held):
    return sorted({a[0] for a in acks} - held)


def load(pattern):
    out = []
    for name in glob.glob(pattern):
        with open(name) as f:
            out += read(f)
    return out


def main(folder, what, *rest):
    acks = load(folder + "/acks.*")
    if what == "missing":
        acks += load(folder + "/bigacks")
        with open(rest[0]) as f:
            held = set(f.read().split())
        print(len(missing(acks, held)), len({a[0] for a in acks}))
        return
    start, end = map(float, rest)
    if what == "count":
        print(len(within(acks, start, end)))
    elif what == "rate":
        print(round(len(within(acks, start, end)) / (end - start)))
    elif what == "pause":
        print("%.1f" % pause(acks, start, end))
    elif what == "latency":
        waits = [a[2] / 1000 for a in within(acks, start, end)]
        print(len(waits), "%.1f %.1f" % (median(waits), percentile(waits, .99)))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(*sys.argv[1:]) if len(sys.argv) > 3 else sys.exit(__doc__)
