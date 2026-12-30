#!/usr/bin/env bash
# The evidence for "Semi-sync 304": Group Replication and semi-sync under the same load, on the same network, with the same faults.
# Every run ends by losing the primary, and counts the writes a client was told are committed that the new primary lacks.
# Usage: 22-group-or-semisync.sh group|semisync-1|semisync-2 zone-lost|cut-off|slow-zone|lossy-zone|bursts|stale
#   semisync-1 and semisync-2 wait for one and for two replicas, and never give up waiting
#   zone-lost   server 3 is killed, and a minute later the primary
#   cut-off     the primary keeps running and keeps its clients, but can't reach the other two
#   slow-zone   server 3 takes 20 milliseconds longer to answer, then the primary is killed
#   lossy-zone  5 percent of the packets to and from server 3 are lost, then the primary is killed
#   bursts      40 megabytes arrive every 10 seconds, then the primary is killed
#   stale       server 3 is cut off for 30 seconds, then the other two die, and only server 3 is left
# RUNS=3 repeats it and prints medians. BREAK=nofault injects nothing: the run must then fail.
# Needs private networks and about 2 gigabytes of free memory. See net-lib.sh. It doesn't use the lab's cluster.
source "$(dirname "$0")/lib.sh"
source "$LABDIR/experiments/net-lib.sh"
system=${1:-} fault=${2:-} PAUSE=0.1 NEED_MB=${NEED_MB:-2000}
source "$LABDIR/experiments/servers-lib.sh"
usage() { die "usage: $0 group|semisync-1|semisync-2 zone-lost|cut-off|slow-zone|lossy-zone|bursts|stale"; }
case $system in
   group) name="Group Replication" ;; semisync-1) name="Semi-sync, waiting for 1 replica" ;;
   semisync-2) name="Semi-sync, waiting for 2 replicas" ;; *) usage ;;
esac
case $fault in
   zone-lost)  hold=60 what="Lose a zone" ;;
   cut-off)    hold=30 what="Cut the primary off, with its clients" ;;
   slow-zone)  hold=20 what="One zone answers slowly" ;;
   lossy-zone) hold=20 what="One zone loses 5 percent of its packets" ;;
   bursts)     hold=30 what="40 megabytes every 10 seconds" ;;
   stale)      hold=30 what="The only survivor was cut off first" ;;
   *) usage ;;
esac
hold=${HOLD:-$hold}
private_net "$@"

intro "$name. $what." <<TXT
Setup:    3 servers, one in each zone of a region. Server 1 is the primary.
          Every link has a round trip of 1 millisecond and carries 1 gigabit per second.
Load:     8 clients next to the primary. Each inserts one tiny row, notes that it was told OK, then pauses 0.1 seconds.
Fault:    after 15 seconds, for $hold seconds.$([ "${BREAK:-}" != nofault ] || echo " NOT INJECTED, on purpose. This run must fail.")
Counting: a write is lost if a client was told OK and the new primary doesn't have it.
TXT
rtt() { echo 1; }; SPEED=125000000
net_up 1 2 3
check_links

group=; [ $system != group ] || group=1
wait_count=${system#semisync-}
extra_cnf() {
   if [ -n "$group" ]; then
      group_cnf $1 "1 2 3"; echo "loose-group_replication_compression_threshold=0"   # so that the bytes can be compared
   else semisync_cnf; fi
}
start_servers 1 2 3
if [ -n "$group" ]; then
   CHANNEL=group_replication_applier
   start_group 1 2 3
else
   for i in 2 3; do q $i -e "SET GLOBAL rpl_semi_sync_${R}_enabled=ON"; done
   q 1 -e "SET GLOBAL rpl_semi_sync_${S}_wait_for_${R}_count=$wait_count, GLOBAL rpl_semi_sync_${S}_enabled=ON"
   follow 2 1; follow 3 1
   wait_for 30 has_clients 1 2
   check "Both replicas can acknowledge" "the primary counts them, so this is the layout the title names" "semi-sync replicas" "$(semi_clients 1)" 2
fi
make_table
setup_line

step "Start the load, and measure it with nothing wrong"
start_load; sleep 5; healthy=$(now) sent=$(bytes_sent 1); sleep 10
start=$(now); before=$(tally rate $healthy $start); n=$(tally count $healthy $start)
check "The clients are being told OK" "without answered writes there is nothing to lose" "more than 30 commits per second" "$(yesno is "$before > 30")" yes
number "commits per second, nothing wrong" "$before"
number "bytes the primary sent for each small commit" "$((($(bytes_sent 1) - sent) / (n > 0 ? n : 1)))"

step "$what"
sent=$(bytes_sent 1) elected=
writable() { local i; for i in "$@"; do [ "$(quick $i 3 'SELECT @@super_read_only')" != 0 ] || return 0; done; return 1; }
if [ "${BREAK:-}" = nofault ]; then note "nothing is done"; else case $fault in
   zone-lost) note "kill -9 server 3"; kill_process 3 ;;
   cut-off) note "server 1 loses its network. Its clients are on the same machine, and still reach it"; node_down 1 ;;
   slow-zone) note "every packet to and from server 3 takes 10 milliseconds"; set_links 3 "1 2" delay=10 ;;
   lossy-zone) note "5 of every 100 packets to and from server 3 are dropped"; set_links 3 "1 2" loss=5 ;;
   bursts) note "4 transactions of 10 megabytes at once, every 10 seconds" ;;
   stale) note "server 3 loses its network. Servers 1 and 2 carry on"; node_down 3 ;;
esac; fi
case $fault in cut-off) cut=1 ;; stale) cut=3 ;; *) cut= ;; esac
[ -z "$cut" ] || check "Server $cut can't be reached" "the fault has to be real" "server 2 can connect to server $cut" "$(yesno reach 2 $cut 3306)" no
[ $fault != zone-lost ] || check "Server 3 is gone" "the fault has to be real" "server 3 answers" "$(yesno quick 3 2 'SELECT 1')" no
if [ $fault = slow-zone ]; then
   peers_up; t=$(on 2 python3 "$NETDIR/peer.py" rtt 5555 10.9.0.2 10.9.0.3); peers_down
   check "Server 3 is slow to answer" "the fault has to be real" "the round trip to it, $t milliseconds, is more than 18" "$(yesno is "${t:-0} > 18")" yes
fi
[ $fail = 0 ] || finish
again=$(resent 1)
case $fault in
   bursts) [ "${BREAK:-}" = nofault ] && sleep $hold || for b in $(seq $((hold / 10))); do for c in 1 2 3 4; do big_write $((b * 10 + c)) 10 & done; sleep 10; done ;;
   cut-off)
      if [ -n "$group" ]; then wait_for $hold writable 2 3 && elected=$(since $start); fi
      while is "$(since $start) < $hold"; do sleep 0.5; done ;;
   zone-lost)
      if [ -n "$group" ]; then
         while [ "$(ask 1 'SELECT COUNT(*) FROM performance_schema.replication_group_members')" = 3 ] && is "$(since $start) < $hold"; do sleep 0.5; done
         removed=$(since $start); number "the group took the dead member off its list after" "$removed" seconds
      fi
      while is "$(since $start) < $hold"; do sleep 0.5; done ;;
   *) sleep $hold ;;
esac
end=$(now)
[ $fault != lossy-zone ] || { again=$(($(resent 1) - again)); check "Packets were lost" "the fault has to be real" "the primary sent $again pieces again, more than 10" "$(yesno [ $again -gt 10 ])" yes; }
[ $fault != bursts ] || check "The bursts arrived" "the fault has to be real" "large transactions were answered" "$(yesno [ -s "$D/bigacks" ])" yes
[ $fail = 0 ] || finish
late=$(tally rate $(add $end -6) $end)
case $fault in
   zone-lost)
      early=$(tally rate $(add $start 2) $(add $start 17))
      number "commits per second, from 2 to 17 seconds after the loss" "$early"
      number "commits per second, at the end of the minute" "$late"
      case $system in
         group)
            check "Writes slow down at first" "the dead member is still on the list, and the group waits for it" "less than 60 percent of the speed before" "$(yesno is "$early < 0.6 * $before")" yes
            check "They still go on" "2 of 3 is a majority" "more than 10 commits per second" "$(yesno is "$early > 10")" yes
            check "The speed comes back by itself" "nobody had to do anything" "more than 80 percent of the speed before" "$(yesno is "$late > 0.8 * $before")" yes ;;
         semisync-1) check "Writes don't notice" "the other replica answers, and one answer is enough" "more than 80 percent of the speed before, all the time" "$(yesno is "$early > 0.8 * $before && $late > 0.8 * $before")" yes ;;
         semisync-2) check "HAZARD: all writes stop" "you asked for three copies and have two servers" "commits per second" "$early, $late" "0, 0" ;;
      esac ;;
   cut-off)
      n=$(tally count $(add $start 1) $end)
      check "The primary that is cut off tells nobody OK" "it can't know if somebody else has taken over" "commits answered from 1 second after the cut" "$n" 0 ;;
   stale)
      number "commits per second while server 3 is away" "$late"
      if [ $system = semisync-2 ]; then check "All writes stop" "there is only one other copy" "commits per second" "$late" 0
      else check "The other two carry on" "so the clients are told OK for rows that server 3 never sees" "more than 10 commits per second" "$(yesno is "$late > 10")" yes; fi ;;
   *)
      number "commits per second at the end of the fault" "$late"
      [ $fault != bursts ] || number "megabytes the primary sent during the bursts" "$((($(bytes_sent 1) - sent) / 1000000))"
      check "Writes go on" "on fast links, a bad network alone doesn't stop either system" "more than half of the speed before" "$(yesno is "$late > 0.5 * $before")" yes ;;
esac

step "Lose the primary, and let another server take over"
T=$(now) alive="2 3"
case $fault in
   cut-off) T=$start; note "server 1 is still running, and still cut off" ;;
   stale) note "servers 1 and 2 die together. Then server 3 gets its network back, but nobody else is left"
      kill_process 1; kill_process 2; node_up 3; alive=3 ;;
   zone-lost) note "kill -9 server 1. Only server 2 is left"; kill_process 1; alive=2 ;;
   *) note "kill -9 server 1"; kill_process 1 ;;
esac
stop_load
if [ -n "$group" ]; then
   if [ "$alive" = "2 3" ]; then
      [ -n "$elected" ] || { wait_for 180 writable 2 3 && elected=$(since $T); }
      check "The group chose a new primary by itself" "nobody had to notice, decide or repoint anything" "a new primary within 3 minutes" "$([ -n "$elected" ] && echo yes || echo no)" yes
      number "new primary after" "${elected:-0}" seconds
      new=2; [ "$(quick 2 3 'SELECT @@super_read_only')" = 0 ] || new=3
   else
      new=$alive
      sleep 30
      check "The last server refuses writes by itself" "one of three is not a majority" "server $new accepts writes after 30 seconds" "$(yesno writable $new)" no
      note "A person steps in and orders it to go on alone:"
      force_group $new
      check "Then it accepts writes" "the order works, whether it is wise or not" "server $new accepts writes" "$([ -n "$NEW" ] && echo yes || echo no)" yes
   fi
   apply_all $new
else
   note "Semi-sync doesn't do this. We stop the replicas, and promote the one that received the most"
   for i in $alive; do q $i -e "STOP REPLICA IO_THREAD"; done
   new=${alive%% *}
   if [ "$alive" = "2 3" ] && [ -n "$(ask 2 "SELECT GTID_SUBTRACT('$(received 3)', '$(received 2)')")" ]; then new=3; fi
   apply_all $new
   q $new -e "STOP REPLICA; RESET REPLICA ALL; SET GLOBAL super_read_only=OFF, read_only=OFF" || die "could not promote server $new"
fi
lost $new
number "writes that a client was told are committed" "$ANSWERED"
number "of those, missing on the new primary" "$LOST"
if [ $fault = stale ] && [ $system != semisync-2 ]; then
   check "HAZARD: answered writes are gone" "server 3 never had them, and it was the only one left to promote" "answered writes are missing" "$(yesno [ $LOST -gt 0 ])" yes
   finish "A server that was cut off first doesn't know what it missed." "Ask what it holds before you force it to take over, whichever system you run."
fi
check "No answered write is lost" "this is the promise: OK means that another server has it" "missing writes" "$LOST" 0
case $fault in
   zone-lost) finish "Losing a zone cost no answered write. What differs is what happened to the speed." ;;
   cut-off) finish "A primary that nobody can reach can't tell anyone OK. That is what you pay for." ;;
   *) finish "The network got worse, writes went on, and every OK was true." ;;
esac
