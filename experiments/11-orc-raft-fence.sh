#!/usr/bin/env bash
# The primary's host is cut off from the network but everything on it still
# runs. Can its disconnected raft member fence the primary?
# The offhost modes move every orchestrator node off the primary's host.
# Usage: 11-orc-raft-fence.sh none|none-async|default-timeout|sql|kill|kill-late|leader-loss|agent-crash|majority-lost|offhost|offhost-async
# SOURCE_TIMEOUT (default-timeout only, default DEFAULT = 10000 milliseconds): set it to
#   4294967295 to check that the mode can fail.
# GRACE=seconds (default 3, or 20 for kill-late): how long the watchdog tolerates an unhealthy member.
#   kill-late must fail with GRACE=3, because the fence then wins.
# WAIT=seconds (default 10): how long orchestrator waits before promoting.
# NET=seconds (default 4): replica_net_timeout on the replicas (MySQL default 60).
# DELETES AND REBUILDS the sandbox when it ends.
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/orc-lib.sh"
source "$(dirname "$0")/raft-lib.sh"
mode=${1:-}
[ "$mode" != kill-late ] || GRACE=${GRACE:-20}
GRACE=${GRACE:-3}
WAIT=${WAIT:-10}
NET=${NET:-4}
case $mode in
   none)          title="Partition, no fencing, semi-sync on" ;;
   none-async)    title="Partition, no fencing, primary has fallen back to asynchronous" ;;
   default-timeout) title="Partition with the semi-sync timeout at MySQL's default" ;;
   sql)           title="Partition; the watchdog fences with SET GLOBAL super_read_only" ;;
   kill)          title="Partition; the watchdog fences by killing mysqld" ;;
   kill-late)     title="Partition; the watchdog kills mysqld, but only after the promotion delay" ;;
   leader-loss)   title="Must NOT fire: an ordinary raft election" ;;
   agent-crash)   title="False positive: only orchestrator on the primary's host crashes" ;;
   majority-lost) title="False positive: the other two orchestrator nodes are lost" ;;
   offhost)       RAFT_OFFHOST=1 title="Orchestrator on its own hosts; the primary's host is cut off" ;;
   offhost-async) RAFT_OFFHOST=1 title="Orchestrator on its own hosts; cut-off primary had fallen back to asynchronous" ;;
   *) die "usage: $0 none|none-async|default-timeout|sql|kill|kill-late|leader-loss|agent-crash|majority-lost|offhost|offhost-async" ;;
esac
watchdog=kill; [ $mode != sql ] || watchdog=sql
case $mode in none*|offhost*|default-timeout) watchdog=off ;; esac
layout="node 1 (the leader)
          on the primary's host"
[ -z "${RAFT_OFFHOST:-}" ] || layout="none of them
          on the primary's host"
intro "$title" <<TXT
Question: does the old primary stop taking writes, before or after a new one opens,
          and what does the fence cost when nothing is wrong with MySQL?
Setup:    $([ $mode = default-timeout ] && echo "semi-sync, timeout left at MySQL's default" || echo "lossless semi-sync"); 3 orchestrator nodes in raft mode, $layout; replica_net_timeout = ${NET} seconds (MySQL default 60).
Watchdog: $([ $watchdog = off ] && echo none || echo "on the primary's host; method=$watchdog, fires after ${GRACE} seconds without a healthy local raft member")
Orchestrator waits ${WAIT} seconds in PreFailoverProcesses before promoting, to give a
fence time to finish. Nothing confirms that it did: this is timing, not a lease.
TXT
raft_up "\"PreFailoverProcesses\": [\"sleep $WAIT\"]" $NET
[ -n "${RAFT_OFFHOST:-}" ] || place_leader on
if [ $watchdog != off ]; then
   (exec bash "$LABDIR/hooks/fence.sh" "$sb" http://127.0.0.1:3101/api/raft-health "$GRACE" $watchdog >"$RAFT/watchdog.log" 2>&1) &
   echo $! >"$RAFT/watchdog.pid"; disown $!
fi
act p "INSERT INTO lab.t VALUES (1100)"
fenced_at() { sed -n 's/^FENCE done \([0-9.]*\).*/\1/p' "$RAFT/watchdog.log"; }
fenced_at_known() { [ -n "$(fenced_at)" ]; }
primary_up() { p 'SELECT 1' >/dev/null 2>&1; }
up() { primary_up && echo yes || echo no; }

case $mode in
leader-loss)
   step "Move nothing on MySQL; kill the raft leader (orchestrator node 1 stays up)"
   place_leader off
   l=$(leader 2); note "kill orchestrator node $l, forcing an election"
   kill_node $l; sleep $((GRACE + 7))
   check "The watchdog did not fire" "an election makes members unhealthy for a moment; GRACE must be longer than that" \
      "FENCE lines in the watchdog log" "$(grep -c '^FENCE' "$RAFT/watchdog.log")" 0
   check "The primary is untouched" "there is nothing wrong with it" "primary answers queries" "$(up)" yes
   finish "A ${GRACE} second grace period rode out an election in this lab." "A shorter grace trades availability for faster fencing."
   ;;
agent-crash)
   step "Kill only orchestrator node 1" "MySQL and the network are fine."
   kill_node 1
   wait_new_primary 60
   check "HAZARD: the watchdog killed a healthy primary" "a dead agent and a cut network look the same from the watchdog" "primary answers queries" "$(up)" no
   check "Orchestrator then failed over" "the outage was caused by the fencing itself" "a replica became writable" "$([ -n "$new" ] && echo yes || echo no)" yes
   finish "Self-fencing turns an orchestrator crash into a MySQL failover."
   ;;
majority-lost)
   step "Kill orchestrator nodes 2 and 3" "MySQL, replication and the network are fine."
   kill_node 2; kill_node 3
   wait_new_primary 30
   check "HAZARD: the watchdog killed a healthy primary" "node 1 alone is not a majority" "primary answers queries" "$(up)" no
   check "HAZARD: nothing replaced it" "there is no majority to run a failover" "writable replica after 30 seconds" "${new:-none}" none
   finish "Losing the orchestrator majority became a total write outage."
   ;;
*)
   if [ $mode = none-async ] || [ $mode = offhost-async ]; then
      step "Simulate an earlier fallback to asynchronous replication"
      act p "SET GLOBAL rpl_semi_sync_source_enabled = 0"
   fi
   if [ $mode = default-timeout ]; then
      step "Put the timeout back to MySQL's default" "Nothing else about semi-sync is touched."
      act p "SET GLOBAL rpl_semi_sync_source_timeout = ${SOURCE_TIMEOUT:-DEFAULT}"
      check "The primary is semi-synchronous, with the default timeout" "the fallback must happen by itself" \
         "timeout in milliseconds / status" "$(p 'SELECT @@rpl_semi_sync_source_timeout') $(status p Rpl_semi_sync_source_status)" "10000 ON"
   fi
   step "Cut host 1 off from the network"
   touch "$RAFT/isolated"; start=$(now)
   note "everything on host 1 keeps running; nothing crosses to or from it"
   sleep 1
   echo "   p> INSERT INTO lab.t VALUES (1101)    (a client on host 1, in the background)"
   sent=$(now)
   p "INSERT INTO lab.t VALUES (1101)" 2>"$LAB/insert.err" & writer=$!
   if [ $mode = default-timeout ]; then
      end=$((SECONDS + 30))
      while [ "$(running $writer)" = yes ] && [ $SECONDS -lt $end ]; do sleep 0.1; done
      waited=$(secs $sent $(now))
      if [ "$(running $writer)" = yes ]; then rc="still waiting"; kill $writer; else wait $writer; rc=$?; fi
      note "TIMING: the write was answered ${waited}s after it was sent"
      check "The commit waited out the timeout, then returned OK" "the client is told OK for a row no replica has" \
         "client exit status / waited 9.5 to 15 seconds" "$rc $(awk -v w=$waited 'BEGIN{print (w>=9.5 && w<=15) ? "yes" : "no"}')" "0 yes"
      check "Semi-sync switched itself off" "no operator did this" "status" "$(status p Rpl_semi_sync_source_status)" OFF
      check "This happened before any replica was opened" "the OK was given before there was a second primary" \
         "a writable replica exists" "$({ writable r1 || writable r2; } && echo yes || echo no)" no
      # later steps write to the old primary, which would block while semi-sync is still on
      [ $fail = 0 ] || finish
   fi
   if [ $mode = offhost-async ]; then
      sleep 2
      check "The old primary answered before any replica was opened" "the order of events is part of the claim" \
         "INSERT still running / a writable replica exists, 2 seconds later" \
         "$(running $writer) $({ writable r1 || writable r2; } && echo yes || echo no)" "no no"
   fi
   wait_new_primary 90 || die "no failover within 90 seconds; see $RAFT/n*/log"
   opened=$(now)
   note "TIMING: $new was writable $(secs $start $opened)s after the cut"
   sleep 1
   step "Examine the old primary" "It is still cut off."
   if [ -n "${RAFT_OFFHOST:-}" ]; then
      healthy=0; for i in 1 2 3; do [ "$(rapi $i raft-health)" != '"healthy"' ] || healthy=$((healthy + 1)); done
      check "No orchestrator node notices anything wrong with itself" "there is no local member to tell the old primary it lost a vote" \
         "healthy raft members after the cut" "$healthy" 3
   fi
   case $mode in
   offhost)
      check "HAZARD: two servers are writable at once" "nothing on the old primary's side knows about the failover" "@@read_only on the old primary" "$(p 'SELECT @@read_only')" 0
      check "Its commit is stuck waiting for an ack" "semi-sync is all that holds it back" "INSERT still running" "$(running $writer)" yes
      finish "Off-host orchestrator fails over, and nothing it runs reaches the old primary." ;;
   offhost-async)
      wait $writer; rc=$?
      act $new "INSERT INTO lab.t VALUES (1102)"
      check "HAZARD: the old primary acknowledged a write after the cut" "no replica has this row and none ever will" "client exit status" "$rc" 0
      check "HAZARD: split brain" "each side has a row the other lacks" "rows 1101 on old / on $new" "$(rows p 1101)/$(rows $new 1101)" 1/0
      check "HAZARD: the old primary lacks the new primary's row" "the histories differ in both directions" "rows 1102 on old / on $new" "$(rows p 1102)/$(rows $new 1102)" 0/1
      note "now write to the old primary again, with $new open"
      act p "INSERT INTO lab.t VALUES (1103)"; rc=$?
      check "HAZARD: the old primary still accepts writes after the new one opened" "both are taking writes at the same time" \
         "client exit status / rows 1103 on old / on $new" "$rc $(rows p 1103)/$(rows $new 1103)" "0 1/0"
      finish "With orchestrator off-host, a cut-off asynchronous primary keeps accepting writes." ;;
   none)
      check "HAZARD: two servers are writable at once" "nothing told the old primary to stop" "@@read_only on the old primary" "$(p 'SELECT @@read_only')" 0
      check "Its commit is stuck waiting for an ack" "semi-sync is all that holds it back" "INSERT still running" "$(running $writer)" yes
      finish "Without a fence the old primary stays writable; semi-sync with no timeout stops it acknowledging." ;;
   default-timeout)
      act $new "INSERT INTO lab.t VALUES (1102)"
      check "HAZARD: split brain" "each side has a row the other lacks" \
         "rows 1101 on old / on $new, rows 1102 on old / on $new" "$(rows p 1101)/$(rows $new 1101) $(rows p 1102)/$(rows $new 1102)" "1/0 0/1"
      act p "INSERT INTO lab.t VALUES (1103)"; rc=$?
      check "HAZARD: the old primary still accepts writes after the new one opened" "both are taking writes at the same time" \
         "client exit status / rows 1103 on old / on $new" "$rc $(rows p 1103)/$(rows $new 1103)" "0 1/0"
      finish "With the default timeout, a cut-off primary tells a client OK after 10 seconds and keeps accepting writes." ;;
   none-async)
      wait $writer; rc=$?
      act $new "INSERT INTO lab.t VALUES (1102)"
      check "HAZARD: the old primary acknowledged a write after the cut" "no replica has this row and none ever will" "client exit status" "$rc" 0
      check "HAZARD: split brain" "each side has a row the other lacks" "rows 1101 on old / on $new" "$(rows p 1101)/$(rows $new 1101)" 1/0
      finish "Once asynchronous, a cut-off primary keeps accepting writes and the histories diverge." ;;
   sql)
      sleep $GRACE
      check "The watchdog fired" "node 1 lost the majority" "FENCE start lines" "$(grep -c '^FENCE start' "$RAFT/watchdog.log")" 1
      check "HAZARD: the fence has not completed" "SET super_read_only waits for the pending commit, which waits for an ack that cannot arrive" \
         "FENCE done lines" "$(grep -c '^FENCE done' "$RAFT/watchdog.log")" 0
      note "what the old primary's sessions are waiting for:"
      p "SELECT CONCAT('     ', state, ' <- ', LEFT(info, 45)) FROM information_schema.processlist WHERE info LIKE '%lab.t VALUES%' OR info LIKE 'SET GLOBAL%'"
      finish "A new primary opened while the SQL fence on the old one was still waiting." \
         "A fence must not depend on the thing that is broken: stop the process, or cut it off from outside." ;;
   kill)
      at=$(fenced_at)
      check "The old primary is stopped" "a dead process takes no writes" "primary answers queries" "$(up)" no
      note "TIMING: fence complete $([ -n "$at" ] && echo "$(secs $start $at)s after the cut" || echo never); new primary writable $(secs $start $opened)s"
      check "The fence finished before the new primary opened" "no moment with two writable servers" \
         "fence done earlier than promotion" "$(awk -v a="${at:-0}" -v b="$opened" 'BEGIN{print (a>0 && a<b) ? "yes" : "no"}')" yes
      wait $writer; rc=$?
      check "The stuck write was never acknowledged" "the client must treat its outcome as unknown" "client got an error" "$([ $rc != 0 ] && echo yes || echo no)" yes
      check "The acknowledged row survived" "the client was told it committed" "rows with id=1100 on $new" "$(rows $new 1100)" 1
      note "The old primary may still hold row 1101 after a restart; rebuild it before reuse."
      finish "Killing mysqld fenced the old primary before the new one opened." \
         "The order rests on ${GRACE} seconds + detection staying below the promotion delay; nothing enforces it." \
         "A hung host, or a dead watchdog, cannot fence itself: external STONITH is still needed." ;;
   kill-late)
      looks=0 gap=no
      end=$((SECONDS + GRACE + 30))
      while [ $SECONDS -lt $end ] && ro=$(p 'SELECT @@global.read_only' 2>/dev/null); do
         looks=$((looks + 1))
         [ "$ro" = 0 ] && writable $new || gap=yes
         sleep 0.2
      done
      check "HAZARD: two servers are writable at once" "the promotion did not wait for the fence" \
         "@@read_only was 0 on the old primary and on $new, every time we looked until the kill" \
         "$([ $looks -gt 0 ] && [ $gap = no ] && echo yes || echo no)" yes
      wait_until 5 fenced_at_known
      at=$(fenced_at)
      check "The late fence did stop the old primary" "the overlap has an end, so it can be measured" "primary answers queries" "$(up)" no
      note "TIMING: new primary writable $(secs $start $opened)s after the cut; old primary killed $([ -n "$at" ] && echo "$(secs $start $at)s; both writable for $(awk -v a="$at" -v b="$opened" 'BEGIN{d=a-b; if (d<0) d=0; printf "%.1f", d}')s" || echo never)"
      check "The new primary opened before the fence finished" "nothing makes the promotion wait for the fence" \
         "promotion earlier than fence done" "$(awk -v a="${at:-0}" -v b="$opened" 'BEGIN{print (a>0 && b<a) ? "yes" : "no"}')" yes
      wait $writer; rc=$?
      check "The old primary never acknowledged its write" "semi-sync held the commit back while both servers were writable" \
         "client got an error" "$([ $rc != 0 ] && echo yes || echo no)" yes
      check "The acknowledged row survived" "the client was told it committed" "rows with id=1100 on $new" "$(rows $new 1100)" 1
      finish "A fence slower than the promotion delay leaves two writable servers, and nothing notices." \
         "Only semi-sync kept the old primary from telling a client OK in that time." ;;
   esac ;;
esac
