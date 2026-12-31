"""Checks medians.py, which sums up RUNS=3. Needs no servers: python3 test_medians.py"""
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
bad = 0


def check(claim, text, want):
    global bad
    with tempfile.NamedTemporaryFile("w", suffix=".txt") as f:
        f.write(text)
        f.flush()
        got = subprocess.run([sys.executable, os.path.join(HERE, "medians.py"), f.name], capture_output=True, text=True).stdout
    ok = got == want
    bad += not ok
    print("   %s  %s%s" % ("PASS" if ok else "FAIL", claim, "" if ok else "\n         expected %r\n         got      %r" % (want, got)))


check("the median is the middle one, not the second one that ran",
      "   NUMBER  lost: 16\n   NUMBER  lost: 8\n   NUMBER  lost: 14\n", "   MEDIAN  lost: 16, 8, 14 -> 14\n")
check("numbers are sorted as numbers, so 9 comes before 11",
      "   NUMBER  lost: 11\n   NUMBER  lost: 12\n   NUMBER  lost: 9\n", "   MEDIAN  lost: 11, 12, 9 -> 11\n")
check("a large number keeps all its digits",
      "   NUMBER  carries: 1912054 bytes per second\n", "   MEDIAN  carries: 1912054 -> 1912054 bytes per second\n")
check("the unit stays, and different numbers aren't mixed",
      "   NUMBER  a: 1.5 seconds\n   NUMBER  b: 2\n   NUMBER  a: 2.5 seconds\n   NUMBER  a: 2.0 seconds\n",
      "   MEDIAN  a: 1.5, 2.5, 2.0 -> 2.0 seconds\n   MEDIAN  b: 2 -> 2\n")
check("other lines are left alone", "   PASS  lost: 3\nNUMBER of things: 4\n", "")
print("RESULT: %d failed" % bad)
print("FAILURES" if bad else "EXPERIMENT PASSED")
sys.exit(bad > 0)
