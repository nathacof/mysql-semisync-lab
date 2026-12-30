#!/usr/bin/env bash
# The evidence for "Semi-sync 403", and for the losses in 401 and 404: a region is gone, or only cut off.
# Usage: 26-region-lost.sh gone LAYOUT | cut-off LAYOUT | guess
#   gone      every server in region A dies at once
#   cut-off   region A and its clients are cut off from the other regions, and keep running
#   guess     the same cut, and region B decides that A is dead. Layout: tailers
#   LAYOUT    tailers, far-replica, stretched, five, five-one-leader or group-and-copy. regions-lib.sh describes them
# RTT=milliseconds between the regions (default 80). RUNS=3 for medians.
# BREAK=nofault: the fault isn't injected, and the run must fail.
# Needs private networks and up to 3 gigabytes of free memory: see net-lib.sh. It doesn't use the lab's cluster.
source "$(dirname "$0")/lib.sh"
mode=${1:-} LAYOUT=${2:-}
[ "$mode" != guess ] || LAYOUT=tailers
case $mode in gone|cut-off|guess) ;; *) die "usage: $0 gone LAYOUT | cut-off LAYOUT | guess" ;; esac
[ "$LAYOUT" != alone ] || die "one server alone has no other region to take over"
source "$LABDIR/experiments/regions-lib.sh"
private_net "$@"

case $mode in
   gone) title="Region A is gone" ;; cut-off) title="Region A is cut off, and keeps running" ;; guess) title="Region A is cut off, and region B guesses that it is dead" ;;
esac
intro "$title. Layout: $LAYOUT." <<TXT
$(describe_layout)
Counting: a write is lost if a client was told OK and the new primary doesn't have it.
TXT
build_layout
warm_up
a=$(in_region A) others=$(outside_a)
far=; for i in $others; do case " $MYSQLS " in *" $i "*) far=${far:-$i} ;; esac; done   # the first MySQL server outside A

step "$title"
T=$(now)
if [ "${BREAK:-}" = nofault ]; then note "NOT INJECTED, on purpose"
elif [ $mode = gone ]; then note "the machines of these servers die together: $a"; kill_machine $a; stop_load
else note "every packet between region A ( $a) and the others ( $others) is dropped"; set_links "$a" "$others" loss=100; fi
check "Region A can't be reached" "the fault has to be real" "server $far can connect to the primary" "$(yesno reach $far 1 3306)" no
[ $fail = 0 ] || finish

if [ $mode = gone ]; then
   step "Take over from another region"
   forced=
   case $LAYOUT in
      tailers|far-replica)
         takeover ask
         if [ $LAYOUT = tailers ]; then
            check "The takeover refuses" "nobody who could have said yes is left to ask" "refused" "$([ -n "$REFUSED" ] && echo yes || echo no)" yes
            step "A person orders it to go on"; takeover force; forced=1
         else check "It doesn't have to be forced" "everyone who could have said yes is in another region" "refused" "$([ -n "$REFUSED" ] && echo yes || echo no)" no; fi ;;
      stretched)
         note "nobody does anything. The group has to notice by itself"
         first_write 120 $others
         check "The group chose a new primary by itself" "2 of 3 servers are left" "a new primary within 2 minutes" "$([ -n "$NEW" ] && echo yes || echo no)" yes ;;
      five|five-one-leader)
         first_write 40 $others
         check "The two servers that are left refuse writes" "3 of 5 were in region A" "one of them accepts writes within 40 seconds" "$([ -n "$NEW" ] && echo yes || echo no)" no
         step "A person orders them to go on"; force_group $others; forced=1 ;;
      group-and-copy)
         note "the whole group was in region A. Replica 4 is asynchronous, and nobody left can say what it missed"
         step "A person orders replica 4 to take over"; forced=1
         q 4 -e "STOP REPLICA IO_THREAD"; apply_all 4; promote 4 ;;
   esac
   check "Another region accepts writes" "otherwise there is nothing to count" "a new primary" "$([ -n "$NEW" ] && echo yes || echo no)" yes
   [ -n "$NEW" ] || finish
   number "first write outside region A after" "$(since $T $WHEN)" seconds
   note "that was in region ${REGION[$NEW]}"
   [ -z "$forced" ] || note "that time includes this script's own waits, and no time for a person to decide"
   count_lost
   case $LAYOUT in
      tailers|group-and-copy)
         check "HAZARD: the last answered writes are gone" "everyone who had said yes was in region A" "writes are missing" "$(yesno [ $LOST -gt 0 ])" yes
         finish "A commit that doesn't wait for another region can be lost with its own." ;;
      five-one-leader)
         note "No check here. In our own runs this lost writes 7 times out of 8, and we don't know why the eighth lost none."
         finish "With one consensus leader the commit is fast, because it doesn't wait for another region. So it can be lost with its own." ;;
   esac
   check "No answered write is lost" "every OK had waited for another region" "missing writes" "$LOST" 0
   finish "The distance on every commit bought this."
fi

# cut-off and guess
watch=20
step "What does each side do?"
NEW= REFUSED=
case $mode/$LAYOUT in
   guess/*) note "region B decides that A is dead"; takeover force ;;
   */tailers|*/far-replica) takeover ask ;;
   */stretched) note "nobody does anything. The group has to notice by itself"; first_write 60 $others ;;
   */five*) first_write $watch $others ;;
   */group-and-copy) note "replica 4 can't tell if region A is dead. Nothing takes over by itself" ;;
esac
while is "$(since $T) < $watch"; do sleep 0.5; done
end=$(now); stop_load
late=$(tally count $(add $T 1) $end)
number "the cut had lasted" "$(since $T $end)" seconds
number "commits region A answered, from 1 second after the cut" "$late"
[ -z "$NEW" ] || number "first write outside region A after" "$(since $T $WHEN)" seconds
case $mode/$LAYOUT in
   */far-replica|*/stretched)
      check "Region A tells nobody OK" "it can't hear a yes from another region" "commits it answered" "$late" 0
      check "Another region takes over" "and it can, whether A is dead or only cut off" "a new primary outside A" "$([ -n "$NEW" ] && echo yes || echo no)" yes
      [ -n "$NEW" ] || finish
      count_lost
      check "No answered write is lost" "there was never a second primary that could say OK" "missing writes" "$LOST" 0
      finish "If every commit waits for another region, nobody has to guess." ;;
   guess/*)
      check "Region B opened a primary" "that was the guess" "server 4 accepts writes" "$([ "$NEW" = 4 ] && echo yes || echo no)" yes
      [ -n "$NEW" ] || finish
      n=$(tally count $WHEN $end)
      check "HAZARD: there are two primaries" "both tell their own clients OK" "region A answered commits after region B had opened" "$([ $n -gt 0 ] && echo yes || echo no)" yes
      count_lost
      check "HAZARD: region B lacks writes that region A has answered" "somebody has to merge two histories, or throw one away" "writes are missing" "$(yesno [ $LOST -gt 0 ])" yes
      finish "A wrong wait costs time. A wrong guess costs data, for as long as it runs." ;;
esac
check "Region A goes on telling clients OK" "it has everyone it needs, and doesn't notice the cut" "it answered commits" "$([ $late -gt 0 ] && echo yes || echo no)" yes
[ $LAYOUT != tailers ] || check "The takeover refuses" "from region B, this looks exactly like a region that is gone" "refused" "$([ -n "$REFUSED" ] && echo yes || echo no)" yes
check "No other region accepts writes" "so there is only one primary" "a primary outside region A" "${NEW:-none}" none
lost $far
number "answered writes that exist only in region A" "$LOST"
check "Nobody outside can see them" "this is what a guess would throw away" "there are some" "$(yesno [ $LOST -gt 0 ])" yes
finish "The region carries on alone, and nobody outside can tell." "Refusing to take over was right, and nobody in region B could have known."
