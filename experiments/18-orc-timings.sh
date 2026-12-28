#!/usr/bin/env bash
# Repeat the failover timings that were measured only once, and report the range.
# Usage: 18-orc-timings.sh        (RUNS=5 runs of each case; about 20 minutes)
# DELETES AND REBUILDS the sandbox after every run.
source "$(dirname "$0")/lib.sh"
RUNS=${RUNS:-5}
intro "Repeated failover timings" <<TXT
Question: how much do the timings of experiments 10 and 11 vary from run to run?
Setup:    $RUNS runs of each case, one after another, each on a rebuilt sandbox.
          kill         WAIT=10, replica_net_timeout = 4 seconds, watchdog kills mysqld
          default-net  WAIT=0,  replica_net_timeout = 60 seconds (MySQL's default), no watchdog
          no-majority  primary's host dies with one orchestrator node already down
Each run has its own log next to this one.
TXT
here=$(dirname "$0") base=${LAB_LOG%.log}
# range: smallest, median and largest of the numbers on stdin
range() { sort -n | awk '{a[NR]=$1} END{if (NR) printf "%s to %s seconds (median %s, %d runs)", a[1], a[NR], a[int((NR+1)/2)], NR; else printf "no timings"}'; }
# repeat NAME SCRIPT MODE [VAR=value...]: sets ok and files
repeat() {
   local name=$1 script=$2 mode=$3 i log; shift 3
   ok=0 files=()
   step "$name: $RUNS runs"
   for i in $(seq $RUNS); do
      log="$base-$name-$i.log"; files+=("$log")
      env "$@" LAB_LOG="$log" bash "$here/$script" $mode >"$log" 2>&1
      if grep -q '^EXPERIMENT PASSED' "$log" && ! grep -q '^ *FAIL ' "$log"; then ok=$((ok + 1)); fi
      note "run $i: $(sed -n 's/^ *TIMING: //p' "$log" | head -1)  $log"
   done
   check "Every $name run behaved the same way" "a range means nothing if some runs did something else" "runs that passed" "$ok" "$RUNS"
}

repeat kill 11-orc-raft-fence.sh kill WAIT=10 NET=4
fence=$(cat "${files[@]}" | sed -n 's/.*TIMING: fence complete \([0-9.]*\)s.*/\1/p' | range)
opened=$(cat "${files[@]}" | sed -n 's/.*TIMING: fence complete .*new primary writable \([0-9.]*\)s.*/\1/p' | range)
repeat default-net 11-orc-raft-fence.sh none WAIT=0 NET=60
slow=$(cat "${files[@]}" | sed -n 's/.*TIMING: r. was writable \([0-9.]*\)s.*/\1/p' | range)
repeat no-majority 10-orc-raft.sh no-majority

step "Results"
note "kill, fence complete:            $fence" "kill, new primary writable:      $opened" \
   "default-net, new primary open:   $slow" "no-majority, no promotion:       $ok of $RUNS runs, 45 seconds each"
finish "Timings above are ranges over $RUNS runs on one machine."
