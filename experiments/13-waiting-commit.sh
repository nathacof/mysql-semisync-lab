#!/usr/bin/env bash
# The evidence for "Semi-sync 102": what happens to a commit while it waits.
# Usage: 13-waiting-commit.sh visibility|cancel|pileup|off|restart|no-replica
# DELETES AND REBUILDS the sandbox when it ends.
source "$(dirname "$0")/lib.sh"
mode=${1:-}
case $mode in
   visibility) title="Who can see a row that no replica has acknowledged?" ;;
   cancel)     title="What cancels a commit that is waiting?" ;;
   pileup)     title="What do several writers look like while one commit waits?" ;;
   off)        title="Turn semi-sync off while commits are waiting" ;;
   restart)    title="Do runtime semi-sync settings survive a crash?" ;;
   no-replica) title="Does the longest timeout always make a commit wait?" ;;
   *) die "usage: $0 visibility|cancel|pileup|off|restart|no-replica" ;;
esac
intro "$title" <<'TXT'
Setup:    lossless semi-sync (AFTER_SYNC), 1 primary and 2 replicas, the longest
          timeout MySQL accepts (4294967295 milliseconds), so a commit does not give up.
          A commit is made to wait by stopping the receiver on both replicas.
TXT
preflight
trap rebuild EXIT

yesno() { "$@" >/dev/null 2>&1 && echo yes || echo no; }
# thread_of ROW: connection id of the INSERT of that row, empty if it is gone
thread_of() { p "SELECT ID FROM performance_schema.processlist WHERE INFO LIKE 'INSERT INTO lab.t VALUES ($1)'"; }
in_state()  { p "SELECT COUNT(*) FROM performance_schema.processlist WHERE STATE='$1'"; }
waiting()   { in_state 'Waiting for semi-sync ACK from replica'; }
bring_back() {
   act r1 "START REPLICA IO_THREAD"; act r2 "START REPLICA IO_THREAD"
}

case $mode in
visibility)
   step "Default wait point, AFTER_SYNC"
   blocked_insert 10
   check "Another session cannot see the row" "nobody can act on data that only the primary has" "rows with id=10 on p" "$(rows p 10)" 0
   act r1 "START REPLICA IO_THREAD"
   wait $writer; rc=$?
   check "One replica coming back ends the wait" "one acknowledgment is enough" "exit code of the INSERT" $rc 0
   check "The row is now visible" "it is acknowledged and committed" "rows with id=10 on p" "$(rows p 10)" 1
   act r2 "START REPLICA IO_THREAD"; wait_until 30 two_replicas

   step "The other wait point, AFTER_COMMIT"
   act p "SET GLOBAL rpl_semi_sync_source_wait_point='AFTER_COMMIT'"
   blocked_insert 11
   check "HAZARD: another session sees the row while its writer still waits" \
      "if the primary dies now, someone has read data that no replica has" "rows with id=11 on p" "$(rows p 11)" 1
   check "Neither replica has it" "the primary holds the only copy" "rows with id=11 on r1 and r2" "$(rows r1 11)$(rows r2 11)" 00
   bring_back; wait $writer
   finish "AFTER_SYNC hides a row until a replica has it; AFTER_COMMIT does not." ;;

cancel)
   step "Set every related timeout to 3 seconds, then block a commit"
   for v in wait_timeout interactive_timeout net_read_timeout net_write_timeout; do act p "SET GLOBAL $v=3"; done
   act p "SET GLOBAL max_execution_time=3000"
   blocked_insert 20
   sleep 9
   check "No session timeout ended the wait" "the session is neither idle nor waiting on the network, and this is not a SELECT" \
      "INSERT still running after 12 seconds" "$(running $writer)" yes

   step "Lower the semi-sync timeout while the commit is waiting"
   act p "SET GLOBAL rpl_semi_sync_source_timeout=1000"
   sleep 5
   check "The waiting commit did not notice" "it keeps the timeout it started with" \
      "sessions waiting for an acknowledgment, 5 seconds later" "$(waiting)" 1
   act p "SET GLOBAL rpl_semi_sync_source_timeout=4294967295"

   step "A client gives up and disconnects"
   echo "   p> INSERT INTO lab.t VALUES (21)    (client killed after 3 seconds)"
   timeout 3 "$sb/p" -u root -e "INSERT INTO lab.t VALUES (21)" 2>/dev/null
   sleep 3
   check "Its session is still on the server" "a client timeout frees nothing on the primary" \
      "server thread for row 21 exists" "$([ -n "$(thread_of 21)" ] && echo yes || echo no)" yes

   step "KILL the first waiting session"
   id=$(thread_of 20); [ -n "$id" ] || die "the waiting session is gone"
   act p "KILL $id"
   wait $writer; rc=$?
   check "The client got an error" "its connection was closed" "INSERT failed" "$([ $rc -ne 0 ] && echo yes || echo no)" yes
   note "The client saw: $(cat "$LAB/insert.err")"
   sleep 3
   check "HAZARD: the commit is still waiting on the server" "KILL does not take back a transaction that is in the binary log" \
      "session state" "$(p "SELECT STATE FROM performance_schema.processlist WHERE ID=$id")" "Waiting for semi-sync ACK from replica"

   step "A replica returns"
   bring_back
   wait_until 60 has_row p 20; wait_until 60 has_row r1 20
   check "HAZARD: the killed commit happened" "the client was told nothing useful, and the row exists" "rows with id=20 on p and r1" "$(rows p 20)$(rows r1 20)" 11
   finish "Once a commit is waiting, nothing done to its client or session undoes it." ;;

pileup)
   step "Block one commit, then send five more writers"
   blocked_insert 30
   pids=$writer
   echo "   p> INSERT INTO lab.t VALUES (31) ... (35)    (five clients in the background)"
   for i in 31 32 33 34 35; do p "INSERT INTO lab.t VALUES ($i)" & pids="$pids $!"; done
   sleep 3
   check "Six writers are stuck" "every new write joins the queue" "INSERT sessions on the primary" \
      "$(p "SELECT COUNT(*) FROM performance_schema.processlist WHERE INFO LIKE 'INSERT INTO lab.t%'")" 6
   check "HAZARD: the semi-sync counter shows one" "do not size a pile-up with it" "Rpl_semi_sync_source_wait_sessions" "$(status p Rpl_semi_sync_source_wait_sessions)" 1
   check "One session waits for the acknowledgment" "it is at the head of the queue" "state 'Waiting for semi-sync ACK from replica'" "$(waiting)" 1
   check "The other five wait behind it" "they show a different state" "state 'waiting for handler commit'" "$(in_state 'waiting for handler commit')" 5
   bring_back
   failed_writers=0; for w in $pids; do wait $w || failed_writers=$((failed_writers + 1)); done
   check "A returning replica releases all six" "the queue drains once the head is acknowledged" "writers that failed" $failed_writers 0
   finish "Count sessions in the process list; the semi-sync counter hides the queue." ;;

off)
   step "Block two commits"
   blocked_insert 40
   first=$writer
   echo "   p> INSERT INTO lab.t VALUES (41)    (running in the background)"
   p "INSERT INTO lab.t VALUES (41)" & second=$!
   sleep 2
   step "Turn semi-sync off"
   act p "SET GLOBAL rpl_semi_sync_source_enabled=0"
   wait $first; rc1=$?; wait $second; rc2=$?
   check "HAZARD: both clients are told OK" "the promise is given up for every commit that was waiting" "exit codes of the INSERTs" "$rc1,$rc2" 0,0
   check "Both rows are visible on the primary" "they are committed" "rows 40 and 41 on p" "$(rows p 40)$(rows p 41)" 11
   check "HAZARD: no replica has either row" "each has one copy" "rows 40 and 41 on r1 and r2" "$(rows r1 40)$(rows r1 41)$(rows r2 40)$(rows r2 41)" 0000

   step "Turn semi-sync back on; the receivers are still stopped"
   act p "SET GLOBAL rpl_semi_sync_source_enabled=1"
   blocked_insert 42
   bring_back; wait $writer; rc=$?
   check "The new commit waited and then completed" "protection is back as soon as it is re-enabled" "exit code of the INSERT" $rc 0
   finish "Turning semi-sync off releases every waiting commit as success." "Turn it back on afterwards." ;;

restart)
   step "Change the timeout at runtime, then block a commit"
   before=$(p "SELECT @@rpl_semi_sync_source_timeout")
   note "the option file sets the timeout to $before"
   act p "SET GLOBAL rpl_semi_sync_source_timeout=4000000000"
   blocked_insert 50
   step "Crash the primary (mysqld_safe restarts it)"
   old_pid=$(cat "$sb"/primary/data/*.pid)
   echo "   kill -9 $old_pid"
   kill -9 "$old_pid"
   wait $writer; rc=$?
   check "The client got an error" "it never received an answer" "INSERT failed" "$([ $rc -ne 0 ] && echo yes || echo no)" yes
   restarted() { [ "$(cat "$sb"/primary/data/*.pid)" != "$old_pid" ] && p "SELECT 1"; }
   wait_until 60 restarted || die "primary did not come back"
   check "The row is there anyway" "crash recovery committed it from the binary log" "rows with id=50 on p" "$(rows p 50)" 1
   check "The runtime setting is gone" "SET GLOBAL does not survive a restart" "rpl_semi_sync_source_timeout" "$(p 'SELECT @@rpl_semi_sync_source_timeout')" "$before"
   finish "An error at COMMIT means the outcome is unknown." "Keep semi-sync settings in the option file or use SET PERSIST." ;;

no-replica)
   step "Allow semi-sync to stop waiting when no replica is connected"
   note "rpl_semi_sync_source_wait_no_replica is ON by default"
   act p "SET GLOBAL rpl_semi_sync_source_wait_no_replica=OFF"
   act r1 "STOP REPLICA IO_THREAD"; act r2 "STOP REPLICA IO_THREAD"
   no_clients() { [ "$(status p Rpl_semi_sync_source_clients)" = 0 ]; }
   note "the primary notices a stopped receiver only when it next sends to it; waiting for that"
   t0=$SECONDS; wait_until 120 no_clients
   check "Precondition: the primary has noticed both are gone" "until then it still waits for them" \
      "Rpl_semi_sync_source_clients" "$(status p Rpl_semi_sync_source_clients)" 0
   note "that took $((SECONDS - t0))s"
   echo "   p> INSERT INTO lab.t VALUES (60)"
   timeout 10 "$sb/p" -u root -e "INSERT INTO lab.t VALUES (60)"; rc=$?
   check "HAZARD: the commit does not wait at all" "the long timeout is not enough on its own" "exit code of the INSERT (124 = still waiting after 10 seconds)" $rc 0
   check "HAZARD: no replica has the row" "the client was told OK for a single copy" "rows with id=60 on r1 and r2" "$(rows r1 60)$(rows r2 60)" 00

   step "The other direction: change the setting while a commit is already waiting"
   act p "SET GLOBAL rpl_semi_sync_source_wait_no_replica=ON"
   bring_back; wait_until 30 two_replicas
   blocked_insert 61
   wait_until 120 no_clients
   check "Precondition: the commit still waits with no replica connected" "ON means keep waiting" \
      "clients, INSERT still running" "$(status p Rpl_semi_sync_source_clients),$(running $writer)" 0,yes
   act p "SET GLOBAL rpl_semi_sync_source_wait_no_replica=OFF"
   sleep 5
   released=$([ "$(running $writer)" = no ] && echo yes || echo no)
   check "HAZARD: the waiting commit is released" "this is a third way out, besides an acknowledgment and disabling semi-sync" \
      "commit released within 5 seconds" "$released" yes
   check "HAZARD: no replica has the row" "it was released with a single copy" "rows with id=61 on r1 and r2" "$(rows r1 61)$(rows r2 61)" 00
   finish "Waiting needs both: a long timeout AND wait_no_replica=ON (the default)." ;;
esac
