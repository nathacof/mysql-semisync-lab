#!/usr/bin/env bash
# The evidence for "Semi-sync 401": what does a commit cost when another region has to say yes?
# Usage: 24-region-latency.sh alone|tailers|far-replica|stretched|five|five-one-leader|group-and-copy [MILLISECONDS]
#   MILLISECONDS is the round trip between regions, 80 if you leave it out. regions-lib.sh describes the layouts.
# CLIENTS=n (default 1), SECS=n seconds of measuring (default 15), RUNS=3 for medians.
# BREAK=near puts every server in one region: far-replica, stretched and five must then fail.
# BREAK=link makes one link too fast: the run must refuse to start.
# Needs private networks and up to 3 gigabytes of free memory: see net-lib.sh. It doesn't use the lab's cluster.
source "$(dirname "$0")/lib.sh"
LAYOUT=${1:-} RTT=${2:-${RTT:-80}} CLIENTS=${CLIENTS:-1} SECS=${SECS:-15}
[[ $RTT =~ ^[0-9]+$ ]] || die "the distance has to be a whole number of milliseconds"
source "$LABDIR/experiments/regions-lib.sh"
private_net "$@"

intro "What does a commit cost with this layout: $LAYOUT, $RTT milliseconds apart?" <<TXT
$(describe_layout)
Load:     $CLIENTS client next to the primary. It inserts one tiny row, notes how long OK took, and pauses $PAUSE seconds.
          3 seconds of warm-up don't count. Then $SECS seconds do.
TXT
build_layout
step "Measure"
start_load; sleep 3; a=$(now); sleep "$SECS"; b=$(now); stop_load; sleep 1
read -r n median p99 < <(tally latency $a $b)
pause=$(tally pause $a $b)
number "commits" "$n"
number "median commit" "$median" milliseconds
number "99th percentile" "$p99" milliseconds
check "Commits never stopped" "a layout that stops now and then has no useful median" "longest pause is under 1 second" "$(yesno is "$pause < 1")" yes
trips=$(awk -v m=$median -v r=$RTT 'BEGIN { printf "%.2f", m / r }')
note "the median is $trips round trips between regions"
case $LAYOUT in
   alone) end="This is what the disk alone costs on your machine. Take it off the other numbers." ;;
   tailers|group-and-copy|five-one-leader)
      check "The median commit doesn't wait for another region" "enough servers nearby can say yes" "less than half a round trip" "$(yesno is "$trips < 0.5")" yes
      end="A nearby yes is cheap. It also means that every yes comes from one region." ;;
   far-replica|five)
      check "A commit pays for one trip to another region" "$([ $LAYOUT = five ] && echo "three of the five servers are nearby, and it waits anyway" || echo "nobody nearby can say yes")" \
         "between 1 and 1.8 round trips" "$(yesno is "$trips >= 1 && $trips < 1.8")" yes
      end="Distance is on the bill of every commit." ;;
   stretched)
      check "A commit pays for the trip about twice" "the group needs two rounds to agree" "between 1.8 and 3 round trips" "$(yesno is "$trips >= 1.8 && $trips < 3")" yes
      end="The group elects by itself, and the second trip is part of the price." ;;
esac
step "Did every answered row arrive everywhere?"
done_=$(ask 1 'SELECT @@gtid_executed' | tr -d '\n')
for i in $MYSQLS; do
   [ $i != 1 ] || continue
   ask $i "SELECT WAIT_FOR_EXECUTED_GTID_SET('$done_', 30)" >/dev/null
   lost $i
   check "Server $i has every answered row" "a fast commit that never arrives is not a commit" "rows missing, of $ANSWERED" "$LOST" 0
done
finish "$end"
