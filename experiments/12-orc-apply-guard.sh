#!/usr/bin/env bash
# Can a PreFailoverProcesses hook enforce "never discard unapplied transactions"?
# Usage: 12-orc-apply-guard.sh healthy|error|repair|expire|checks|restart
# DELETES AND REBUILDS the sandbox when it ends.
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/orc-lib.sh"
mode=${1:-}
case $mode in
   healthy) title="The guard must not block a safe failover" ;;
   error)   title="The acknowledging replica's applier has stopped: the guard aborts" ;;
   repair)  title="After an abort: does repairing the replica restart the failover?" ;;
   expire)  title="After an abort: what does the recovery block period do?" ;;
   checks)  title="The guard on its own: when does it refuse?" ;;
   restart) title="After an abort: restarting the stuck replica destroys the row and fools the guard" ;;
   *) die "usage: $0 healthy|error|repair|expire|checks|restart" ;;
esac
intro "$title" <<TXT
Question: does a hook that checks received-but-not-applied transactions keep the
          acknowledged row, and what happens to the cluster after it says no?
Setup:    lossless semi-sync; orchestrator manages semi-sync; the hook
          hooks/pre-failover-check.sh runs in PreFailoverProcesses.
TXT
HOOKLOG="$LABDIR/orc/pre-failover.log"
mkdir -p "$LABDIR/orc"; : >"$HOOKLOG"
hook_said() { grep -q "$1" "$HOOKLOG"; }
show_hook() { note "the hook's log:"; sed 's/^[^ ]* /     /' "$HOOKLOG"; }

if [ $mode = checks ]; then
   preflight
   trap rebuild EXIT
   both="127.0.0.1:$(r1 'SELECT @@port'),127.0.0.1:$(r2 'SELECT @@port')"
   guard() {   # guard REPLICA_LIST COUNT -> prints allow or abort
      : >"$HOOKLOG"
      if ORC_REPLICA_HOSTS=$1 ORC_COUNT_REPLICAS=$2 ORC_FAILED_HOST=127.0.0.1 ORC_FAILED_PORT=0 \
         DRAIN=8 bash "$LABDIR/hooks/pre-failover-check.sh" "$sb" "$HOOKLOG"; then echo allow; else echo abort; fi
   }
   restart_receivers() { act r1 "START REPLICA IO_THREAD"; act r2 "START REPLICA IO_THREAD"; }
   hold() {   # keep r1's applier waiting on a table lock for $1 seconds
      r1 "LOCK TABLES lab.t READ; SELECT SLEEP($1); UNLOCK TABLES" >/dev/null &
      holder=$!
      sleep 1
      act p "INSERT INTO lab.t VALUES ($2)"
      sleep 1
      check "Precondition: r1 has a backlog" "without one this step would test nothing" "rows with id=$2 on r1" "$(rows r1 $2)" 0
   }

   step "Both replicas are healthy"
   check "It allows the failover" "nothing is unapplied" "verdict" "$(guard "$both" 2)" allow
   restart_receivers

   step "The replica list is shorter than the replica count"
   check "It refuses" "a replica it was not told about may hold the only copy" "verdict" "$(guard "${both%,*}" 2)" abort
   show_hook

   step "A listed replica cannot be reached"
   check "It refuses" "it cannot know what that replica holds" "verdict" "$(guard "${both%,*},127.0.0.1:1" 2)" abort
   show_hook
   restart_receivers

   step "r1's applier is slow: blocked for 4 seconds, the guard waits up to 8 seconds"
   hold 4 801
   check "It waits, then allows" "a backlog that drains is not a reason to abort" "verdict" "$(guard "$both" 2)" allow
   check "r1 applied the row while the guard waited" "it really did drain" "rows with id=801 on r1" "$(rows r1 801)" 1
   wait $holder; restart_receivers

   step "r1's applier is stuck: blocked for 20 seconds, the guard waits up to 8 seconds"
   hold 20 802
   check "It refuses" "the wait is bounded, so a stuck applier cannot hang the failover forever" "verdict" "$(guard "$both" 2)" abort
   show_hook
   wait $holder
   finish "The guard allows only when every replica it was told about has applied all it received."
fi

export ORC_EXTRA="\"PreFailoverProcesses\": [\"bash $LABDIR/hooks/pre-failover-check.sh $sb $HOOKLOG\"]"
[ $mode != expire ] || export ORC_EXTRA="$ORC_EXTRA, \"RecoveryPeriodBlockSeconds\": 60"
orc_up

if [ $mode = healthy ]; then
   step "Commit a row, then kill the primary"
   act p "INSERT INTO lab.t VALUES (701)"
   kill_primary
   wait_failover
   show_hook
   check "The guard allowed the failover" "nothing was unapplied" "hook verdict OK" "$(hook_said ' OK:' && echo yes || echo no)" yes
   check "The acknowledged row survived" "the client was told it committed" "rows with id=701 on $new" "$(rows $new 701)" 1
   finish "With healthy appliers the guard adds a check and the failover proceeds."
fi

step "Stop the applier on r1 with an error, and stop r2 receiving"
act r1 "SET GLOBAL super_read_only=0; SET sql_log_bin=0; INSERT INTO lab.t VALUES (700); SET GLOBAL super_read_only=1"
act p "INSERT INTO lab.t VALUES (700)"
sleep 5
act r2 "STOP REPLICA IO_THREAD"
act p "INSERT INTO lab.t VALUES (701)"
acked=$(p "SELECT @@global.gtid_executed" | sed 's/\\n//g')
note "row 701 is committed; only r1's relay log has it besides the primary"

step "Kill the primary"
kill_primary
wait_until 60 hook_said ABORT || die "the hook did not run; see $HOOKLOG"
note "watch for 45 seconds: a promotion here takes well over 10 seconds, so a short look would prove nothing"
promoted() { writable r1 || writable r2; }
wait_until 45 promoted
show_hook
check "No replica was promoted" "the guard said no" "writable replica within 45 seconds" "$(promoted && echo yes || echo none)" none
has_all_acked=$(r1 "SELECT GTID_SUBSET('$acked', CONCAT_WS(',', @@global.gtid_executed, (SELECT RECEIVED_TRANSACTION_SET FROM performance_schema.replication_connection_status)))")
check "r1 still holds every acknowledged transaction" "row 701 exists nowhere else; experiment 7 loses it here" \
   "r1 received or applied all acknowledged GTIDs" "$([ "$has_all_acked" = 1 ] && echo yes || echo no)" yes
if [ $mode = restart ]; then
   step "Restart r1, as an operator might to clear a stuck applier (the primary is still dead)"
   note "relay_log_recovery=$(r1 'SELECT @@relay_log_recovery') on r1: at startup MySQL discards the relay log and re-fetches from the source"
   "$sb/node1/restart" >/dev/null 2>&1 || die "could not restart r1"
   wait_until 60 r1 'SELECT 1' || die "r1 did not come back"
   sleep 5
   left=$(r1 "SELECT GTID_SUBTRACT(RECEIVED_TRANSACTION_SET, @@global.gtid_executed) FROM performance_schema.replication_connection_status")
   check "HAZARD: r1 reports nothing left to apply" "its relay log is gone and the dead source cannot resend it" "pending transactions" "${left:-none}" none
   check "DATA LOSS: row 701 is not on r1" "that relay log held the only copy outside the dead primary" "rows with id=701 on r1" "$(rows r1 701)" 0
   r2 "START REPLICA IO_THREAD"
   verdict=$(ORC_REPLICA_HOSTS=127.0.0.1:$(r1 'SELECT @@port'),127.0.0.1:$(r2 'SELECT @@port') ORC_COUNT_REPLICAS=2 ORC_FAILED_HOST=127.0.0.1 ORC_FAILED_PORT=0 \
      bash "$LABDIR/hooks/pre-failover-check.sh" "$sb" "$HOOKLOG" && echo allow || echo abort)
   check "HAZARD: the guard now allows the failover" "it can only see what the replica still has" "verdict" "$verdict" allow
   finish "Never restart a replica that holds unapplied transactions while its source is down." \
      "The guard cannot detect data that a restart has already discarded."
fi
if [ $mode = expire ]; then
   hook_runs() { grep -c 'start:' "$HOOKLOG"; }
   step "Leave r1 broken and wait past the block period (lowered to 60 seconds; default 3600 seconds)"
   before=$(hook_runs)
   sleep 150
   show_hook
   check "Orchestrator tried again once the block expired" "expiry re-arms detection" "more hook runs than $before" \
      "$([ "$(hook_runs)" -gt "$before" ] && echo yes || echo no)" yes
   check "It still did not promote" "the guard re-checks every attempt" "r1 and r2 read_only" "$(r1 'SELECT @@read_only')$(r2 'SELECT @@read_only')" 11
   finish "The block is a timer, 3600 seconds by default; shortening it retries sooner but shortens flap protection too."
fi
[ $mode = repair ] || finish "The guard kept the only surviving copy. The price is no primary until someone acts."

step "An operator repairs r1"
act r1 "SET GLOBAL super_read_only=0; SET sql_log_bin=0; DELETE FROM lab.t WHERE id=700; SET GLOBAL super_read_only=1"
act r1 "START REPLICA SQL_THREAD"
wait_until 30 has_row r1 701
check "r1 has applied the row" "the relay log was kept" "rows with id=701 on r1" "$(rows r1 701)" 1
note "wait 30 seconds: will orchestrator notice and fail over?"
wait_new() { writable r1 || writable r2; }
wait_until 30 wait_new
check "HAZARD: the failover does not restart by itself" "the aborted attempt counts as a recovery and blocks the next one" \
   "writable replica 30 seconds after the repair" "$(wait_new && echo yes || echo none)" none

step "Acknowledge the blocked recovery"
dead_key=$(sed -n 's/.*failed=\([^ ]*\).*/\1/p' "$HOOKLOG" | head -1)
note "GET /api/ack-recovery/cluster/$dead_key?comment=repaired"
code=$(api "ack-recovery/cluster/$dead_key?comment=repaired" | sed -n 's/.*"Code":"\([A-Z]*\)".*/\1/p')
check "Orchestrator accepted the acknowledgment" "this lifts the block" "API response code" "${code:-none}" OK
wait_failover
show_hook
check "The failover ran and promoted the repaired replica" "it has applied the most" "new primary" "$new" r1
check "The acknowledged row survived" "the client was told it committed" "rows with id=701 on $new" "$(rows $new 701)" 1
finish "A pre-failover guard keeps the row." "An abort also disarms failover until it is acknowledged, so it must page someone."
