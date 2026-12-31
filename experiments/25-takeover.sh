#!/usr/bin/env bash
# The evidence for "Semi-sync 402": who do you have to ask before you take over, and is asking enough?
# Usage: 25-takeover.sh primary-dies|primary-and-tailer-die|primary-alive|not-stopped|uninvited-voter
#   primary-dies            both log tailers can be asked. Nothing may be lost
#   primary-and-tailer-die  one tailer is silent. The takeover must refuse, until a person forces it
#   primary-alive           nothing is broken, but somebody orders a takeover anyway. The tailers are stopped, then read
#   not-stopped             the same mistake, and the tailers are read but not stopped
#   uninvited-voter         the replica in the other region has semi-sync on by mistake, and both tailers die
# RTT=milliseconds between the regions (default 80). RUNS=3 for medians.
# BREAK=nofault    the fault isn't injected: the run must fail.
# BREAK=norecover  primary-dies, without asking the tailers: the run must fail, because rows are lost.
# Needs private networks and about 2 gigabytes of free memory: see net-lib.sh. It doesn't use the lab's cluster.
source "$(dirname "$0")/lib.sh"
mode=${1:-} LAYOUT=tailers NEED_MB=${NEED_MB:-2000} UNINVITED= NOT_STOPPED=
case $mode in
   primary-dies)           title="The primary dies. Can the other region take over without losing a write?" ;;
   primary-and-tailer-die) title="The primary and one of its two log tailers die. Is the other tailer enough?" ;;
   primary-alive)          title="Somebody takes over by mistake. Stop the tailers first, then read them" ;;
   not-stopped)            title="Somebody takes over by mistake. Read the tailers, and don't stop them"; NOT_STOPPED=1 ;;
   uninvited-voter)        title="A replica that wasn't meant to vote says yes"; UNINVITED=1 ;;
   *) die "usage: $0 primary-dies|primary-and-tailer-die|primary-alive|not-stopped|uninvited-voter" ;;
esac
[ "${BREAK:-}" != norecover ] || [ $mode = primary-dies ] || die "BREAK=norecover is for primary-dies"
[[ ${BREAK:-} != nofault || $mode != primary-alive && $mode != not-stopped ]] || die "$mode has no fault to leave out"
source "$LABDIR/experiments/regions-lib.sh"
private_net "$@"

intro "$title" <<TXT
$(describe_layout)
          A log tailer stores the primary's binary log and says yes. It has no tables.
Rule:     a commit needs the primary and 1 of its 2 tailers. So with the primary gone, only both tailers together
          know every write that a client was told is committed.
Counting: a write is lost if a client was told OK and the new primary doesn't have it.
TXT
build_layout
warm_up

step "The fault"
T=$(now)
case $mode in
   primary-dies) dead="1" ;; primary-and-tailer-die) dead="1 2" ;; uninvited-voter) dead="2 3" ;; *) dead= ;;
esac
if [ -z "$dead" ]; then note "none. The primary is healthy, and its clients are writing"
else
   note "the machines of these servers die: $dead"
   [ "${BREAK:-}" = nofault ] && note "NOT INJECTED, on purpose" || kill_machine $dead
   for i in $dead; do
      port=3306; [ $i = 1 ] || port=33060
      check "Server $i can't be reached" "the fault has to be real" "server 5 can connect to it" "$(yesno reach 5 $i $port)" no
   done
   [ $fail = 0 ] || finish
fi

if [ $mode = uninvited-voter ]; then
   sleep 1; a=$(now); sleep 8; b=$(now)
   read -r n median _ < <(tally latency $a $b)
   number "commits answered in 8 seconds" "$n"
   number "median commit" "$median" milliseconds
   check "HAZARD: commits carry on with both tailers dead" "replica 4 asked for semi-sync, so the primary counts its yes" "commits are answered" "$([ $n -gt 0 ] && echo yes || echo no)" yes
   check "Each one waited for the other region" "that shows who said yes" "the median is at least one round trip" "$(yesno is "$median >= $RTT * 0.9")" yes
   step "What would a takeover learn that asks only the two tailers?"
   note "both are dead, so we read the logs they left on disk, which is the best they could ever answer"
   stop_load; number "the clients wrote on without a tailer for" "$(since $T)" seconds; sleep 1
   "$B/bin/mysqlbinlog" --no-defaults --base64-output=decode-rows -v "$D"/t2/*.bin "$D"/t3/*.bin 2>"$D/mysqlbinlog.log" | sed -n "s/^###   @1='\(.*\)'$/\1/p" | sort -u >"$D/tailers"
   [ -s "$D/tailers" ] || die "could not read the tailers' logs: $(tail -2 "$D/mysqlbinlog.log")"
   read -r LOST ANSWERED < <(tally missing "$D/tailers")
   number "writes that a client was told are committed" "$ANSWERED"
   number "of those, on neither tailer" "$LOST"
   check "HAZARD: the takeover would miss answered writes" "a server that nobody asks said yes to them" "writes are missing" "$(yesno [ $LOST -gt 0 ])" yes
   finish "The rule only holds if you know everyone who can say yes." \
      "Keep rpl_semi_sync_replica_enabled = OFF on the others, and watch how many the primary counts."
fi

step "Take over from region B"
case $mode in primary-dies|primary-and-tailer-die) stop_load ;; esac
if [ "${BREAK:-}" = norecover ]; then
   note "BROKEN ON PURPOSE: nobody asks the tailers"
   q 4 -e "STOP REPLICA IO_THREAD"; apply_all 4; promote 4
else takeover ask; fi

if [ $mode = primary-and-tailer-die ]; then
   check "The takeover refuses" "the silent tailer can hold a write that the other one never saw" "refused" "$([ -n "$REFUSED" ] && echo yes || echo no)" yes
   check "Nobody accepts writes" "waiting is the price of not guessing" "server 4 accepts writes" "$([ "$(ask 4 'SELECT @@super_read_only')" = 0 ] && echo yes || echo no)" no
   step "A person decides to go on anyway"
   takeover force
   check "Server 4 takes over" "an order is an order" "server 4 accepts writes" "$([ -n "$NEW" ] && echo yes || echo no)" yes
   count_lost
   note "If that says 0, the tailer that was left had everything. It had no way to prove it."
   finish "One silent tailer is enough to stop a safe takeover." "Going on is a decision for a person who knows what is at stake."
fi
check "The takeover went through" "both tailers could be asked" "server 4 accepts writes" "$([ -n "$NEW" ] && echo yes || echo no)" yes
[ -n "$NEW" ] || finish
number "server 4 accepted a write after" "$(since $T $WHEN)" seconds

case $mode in primary-alive|not-stopped)
   sleep 5; end=$(now); stop_load
   late=$(tally count $(add $WHEN 0.5) $end)
   number "commits the old primary answered after server 4 had opened" "$late" ;;
esac
count_lost
if [ $mode = not-stopped ]; then
   check "HAZARD: the old primary went on telling clients OK" "the tailers still say yes to it" "it answered commits after the takeover" "$([ $late -gt 0 ] && echo yes || echo no)" yes
   check "HAZARD: answered writes are missing" "the new primary read the logs too early" "writes are missing" "$(yesno [ $LOST -gt 0 ])" yes
   finish "Reading a tailer is only half of the job. Nothing it said stays true while it follows the old primary."
fi
[ $mode != primary-alive ] || check "The old primary can't tell anyone OK anymore" "nobody is left to say yes to it" "commits it answered after the takeover" "$late" 0
check "No answered write is lost" "every one of them was on a tailer, and both were asked" "missing writes" "$LOST" 0
finish "Reach everyone who could have said yes, stop them, read them, and only then promote."
