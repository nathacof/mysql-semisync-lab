"""Sums up several runs: every value of each number they printed, then the median.

medians.py FILE     reads the lines that start with NUMBER. Runs are only combined if they gave the number the same name
"""
import re
import sys

seen = {}
for line in open(sys.argv[1]):
    m = re.match(r"   NUMBER  (.*): (-?[0-9.]+)( .*)?$", line)
    if m:
        seen.setdefault((m[1], m[3] or ""), []).append(m[2])
for (name, unit), values in seen.items():
    print("   MEDIAN  %s: %s -> %s%s" % (name, ", ".join(values), sorted(values, key=float)[(len(values) - 1) // 2], unit))
