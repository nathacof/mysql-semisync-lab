#!/usr/bin/env bash
# Smaller claims the posts make, each tested against real servers.
# Usage: 16-evidence-gaps.sh after-commit|persist|fail-if-lagging|hook-ampersand|returned-write
# DELETES AND REBUILDS the sandbox when it ends.
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/orc-lib.sh"
mode=${1:-}
case $mode in
   after-commit)    title="AFTER_COMMIT: a row someone read disappears at failover" ;;
   persist)         title="SET PERSIST: does a restarted primary still wait for a replica?" ;;
   fail-if-lagging) title="Does FailMasterPromotionIfSQLThreadNotUpToDate save the row?" ;;
   hook-ampersand)  title="A PreFailoverProcesses hook ending in & cannot stop a failover" ;;
   returned-write)  title="A client reaches the old primary before you block writes" ;;
   *) die "usage: $0 after-commit|persist|fail-if-lagging|hook-ampersand|returned-write" ;;
esac
intro "$title" <<'TXT'
Setup:    1 primary and 2 replicas with semi-sync and the longest timeout; the
          settings that differ are shown in the steps.
TXT

case $mode in
after-commit)
   preflight
   trap rebuild EXIT
   step "Switch to AFTER_COMMIT and block a commit"
   act p "SET GLOBAL rpl_semi_sync_source_wait_point='AFTER_COMMIT'"
   blocked_insert 10
   check "Another session reads the row" "an application could now act on it" "rows with id=10 on p" "$(rows p 10)" 1
   step "The primary dies; promote r1"
   kill_primary; wait $writer
   act r1 "STOP REPLICA; RESET REPLICA ALL; SET GLOBAL super_read_only=0; SET GLOBAL read_only=0"
   check "HAZARD: the row that was read is gone" "no replica ever had it" "rows with id=10 on the new primary" "$(rows r1 10)" 0
   finish "With AFTER_COMMIT, readers can see data that a failover then removes." ;;
persist)
   preflight
   trap rebuild EXIT
   step "Persist a semi-sync setting, stop the receivers, crash the primary"
   act p "SET PERSIST rpl_semi_sync_source_enabled=1; SET PERSIST rpl_semi_sync_source_timeout=4000000000"
   act r1 "STOP REPLICA IO_THREAD"; act r2 "STOP REPLICA IO_THREAD"
   pid=$(cat "$sb"/primary/data/*.pid)
   echo "   kill -9 $pid    (mysqld_safe restarts it)"
   kill -9 "$pid"
   restarted() { local new=$(cat "$sb"/primary/data/*.pid 2>/dev/null); [ -n "$new" ] && [ "$new" != "$pid" ] && p 'SELECT 1'; }
   wait_until 90 restarted || die "primary did not restart"
   check "The persisted value beats the option file" "SET PERSIST survives a restart" "rpl_semi_sync_source_timeout" "$(p 'SELECT @@rpl_semi_sync_source_timeout')" 4000000000
   check "No replica is attached" "this is the case in question" "Rpl_semi_sync_source_clients" "$(status p Rpl_semi_sync_source_clients)" 0
   echo "   p> INSERT INTO lab.t VALUES (20)    (running in the background)"
   p "INSERT INTO lab.t VALUES (20)" 2>/dev/null & writer=$!
   sleep 12
   check "The write is not accepted" "it waits for a replica instead of answering OK" "INSERT still running after 12 seconds" "$(running $writer)" yes
   act r1 "START REPLICA IO_THREAD"; wait $writer
   check "It completes when a replica returns" "the wait was for the acknowledgment" "exit code of the INSERT" $? 0
   finish "A restarted primary with semi-sync persisted does not answer OK on its own." ;;
fail-if-lagging)
   # orchestrator refuses to start with this and DelayMasterPromotion... both true
   export ORC_EXTRA='"FailMasterPromotionIfSQLThreadNotUpToDate": true, "DelayMasterPromotionIfSQLThreadNotUpToDate": false'
   orc_up
   note "changed: FailMasterPromotionIfSQLThreadNotUpToDate = true; DelayMasterPromotion... = false (they exclude each other)"
   step "r1 stops applying but keeps acknowledging; r2 stops receiving"
   act r1 "SET GLOBAL super_read_only=0; SET sql_log_bin=0; INSERT INTO lab.t VALUES (700); SET GLOBAL super_read_only=1"
   act p "INSERT INTO lab.t VALUES (700)"; sleep 5
   act r2 "STOP REPLICA IO_THREAD"
   act p "INSERT INTO lab.t VALUES (701)"
   check "The client was told row 701 committed" "r1 acknowledged it" "exit code of the INSERT" $? 0
   step "The primary dies"
   kill_primary; wait_failover; sleep 15
   check "r2 is promoted" "the setting inspects the chosen replica, and r2 is up to date" "promoted replica" "$new" r2
   check "HAZARD: the acknowledged row is lost" "the setting does not look at the replica that holds it" "rows with id=701 on r1 and r2" "$(rows r1 701)$(rows r2 701)" 00
   finish "FailMasterPromotionIfSQLThreadNotUpToDate does not prevent this loss." ;;
hook-ampersand)
   export ORC_EXTRA='"PreFailoverProcesses": ["exit 1 &"]'
   orc_up
   note 'added: PreFailoverProcesses = ["exit 1 &"]    (a fencing step that fails)'
   act p "INSERT INTO lab.t VALUES (600)"
   step "The primary dies"
   kill_primary
   opened() { writable r1 || writable r2; }
   check "HAZARD: the failover goes ahead" "orchestrator does not wait for a hook ending in &" \
      "a replica became writable within 60 seconds" "$(wait_until 60 opened && echo yes || echo no)" yes
   hook_failed() { grep -q 'PreFailoverProcesses hook .*(async) failed' "$LABDIR/orc/orchestrator.log"; }
   check "The hook really did fail" "otherwise this proves nothing" \
      "async failure in orchestrator's log" "$(wait_until 10 hook_failed && echo yes || echo no)" yes
   finish "Never end a fencing hook with &." ;;
returned-write)
   preflight
   trap rebuild EXIT
   # crash mysqld and its supervisor, then start it again by hand
   crash_and_restart() {
      pid=$(cat "$sb"/primary/data/*.pid); safe=$(ps -o ppid= -p "$pid" | tr -d ' ')
      ps -o args= -p "$safe" | grep -q mysqld_safe || die "parent of mysqld is not mysqld_safe; not killing it"
      echo "   kill -9 mysqld (pid $pid) and mysqld_safe (pid $safe), then start it"
      kill -9 "$safe" "$pid"
      gone() { ! kill -0 "$pid" 2>/dev/null && ! kill -0 "$safe" 2>/dev/null; }
      wait_until 60 gone || die "the killed primary is still in the process table"
      "$sb/primary/start" >/dev/null || die "primary did not start"
      answers() { p 'SELECT 1'; }
      wait_until 60 answers || die "primary is not answering"
   }
   step "The primary crashes and returns; the option file enables semi-sync source"
   act r1 "STOP REPLICA IO_THREAD"; act r2 "STOP REPLICA IO_THREAD"
   crash_and_restart
   echo "   p> INSERT INTO lab.t VALUES (9)    (a client with the old address)"
   p "INSERT INTO lab.t VALUES (9)" 2>/dev/null & writer=$!
   sleep 8
   check "The client's write hangs" "no replica is there to acknowledge it" "INSERT still running after 8 seconds" "$(running $writer)" yes
   echo "   p> SET GLOBAL super_read_only=1    (in the background)"
   p "SET GLOBAL super_read_only=1" & blocker=$!
   sleep 8
   check "HAZARD: blocking writes hangs too" "it waits for the stuck commit to finish" "SET still running after 8 seconds" "$(running $blocker)" yes
   act p "SET GLOBAL rpl_semi_sync_source_enabled=0"
   wait $writer; wrote=$?
   wait $blocker
   check "HAZARD: the stuck client is told OK" "turning source mode off releases its commit" "exit code of the INSERT" "$wrote" 0
   check "Writes are now blocked" "the pending SET completes" "@@super_read_only" "$(p 'SELECT @@super_read_only')" 1

   step "The same crash with super_read_only set to come on at startup"
   act p "SET PERSIST_ONLY super_read_only=ON"
   crash_and_restart
   check "It boots read-only" "nothing has to be typed in time" "@@super_read_only" "$(p 'SELECT @@super_read_only')" 1
   refused=$(timeout 10 "$sb/p" -u root -e "INSERT INTO lab.t VALUES (10)" 2>&1)
   check "A client's write is rejected" "it gets an error, not a hang or a false OK" "error 1290 returned" "$(grep -q 'ERROR 1290' <<<"$refused" && echo yes || echo no)" yes
   finish "Put super_read_only=ON in the option file; promotion turns it off." ;;
esac
