"""Is the counting right? No server needed: python3 experiments/net/test_tally.py"""
import sys
sys.dont_write_bytecode = True
from tally import median, missing, pause, percentile, read, within

bad = 0


def check(what, why, got, want):
    global bad
    ok = got == want
    bad += not ok
    print(f"   {'PASS' if ok else 'FAIL'}  {what}\n         Why it matters: {why}\n         Measured:       {got}" + ("" if ok else f", but expected {want}"))


acks = read(["1/1\t1.0\t3000\n", "1/2\t2.0\t5000\n", "2/1\t6.0\t90000\n"])
check("An answered write that the new primary lacks is named", "this is the number the posts are about",
      missing(acks, {"1/1", "2/1"}), ["1/2"])
check("Extra rows on the new primary are not a loss", "a row nobody was told about may exist",
      missing(acks, {"1/1", "1/2", "2/1", "9/9"}), [])
check("An empty new primary has lost everything", "a server that can't be read must not look safe", len(missing(acks, set())), 3)
check("A half-written line is not an answer", "a client that was cut off was told nothing",
      read(["1/3\t7.0\t20", "1/4\n"]), [])
check("Only the asked time counts", "before and during a fault must not mix", len(within(acks, 1, 3)), 2)
check("The longest pause is between two answers", "a stop shows up here first", pause(acks, 1, 7), 4.0)
check("A pause that runs into the end counts", "writes that never come back are the worst case", pause(acks, 1, 20), 14.0)
check("No answer at all is one long pause", "a total stop must not count as no pause", pause([], 0, 10), 10)
check("The median of an even count is a measured value", "it must not invent a time nobody waited", median([4, 1, 3, 2]), 2)
check("The 99th percentile is near the slowest", "it shows the commits a median hides", percentile(range(1, 101), .99), 99)
print(f"\nRESULT: {bad} failed")
print("FAILURES" if bad else "EXPERIMENT PASSED")
sys.exit(bad > 0)
