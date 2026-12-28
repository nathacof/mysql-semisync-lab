#!/usr/bin/env bash
# Can an ACKNOWLEDGED transaction be lost in an orchestrator failover?
# r1 receives and acks it but cannot apply; r2 applied more but never got it.
# Usage: 7-orc-lost-ack.sh lock|error
#   lock   apply on r1 waits on a table lock (temporary stall)
#   error  apply on r1 stops with a duplicate key (a stray local write)
# DELETES AND REBUILDS the sandbox when it ends.
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/orc-lib.sh"
mode=${1:-}
[ "$mode" = lock ] || [ "$mode" = error ] || die "usage: $0 lock|error"
stall="a table lock makes r1's applier wait (a temporary stall)"
[ $mode != error ] || stall="a stray local row makes r1's applier stop with a duplicate key error"
intro "Can an acknowledged transaction be lost in failover? ($mode)" <<TXT
Question: semi-sync means a replica RECEIVED each commit. Does failover keep it?
Setup:    lossless semi-sync; orchestrator manages semi-sync and failover.
          On r1, $stall.
Steps:    commit 700 (both replicas receive, only r2 applies); stop r2 receiving;
          commit 701 (only r1 can acknowledge); kill the primary.
TXT
orc_up

step "Stall apply on r1"
if [ $mode = lock ]; then
   echo "   r1> LOCK TABLES lab.t READ; SELECT SLEEP(300);    (kept open in the background)"
   printf 'LOCK TABLES lab.t READ; SELECT SLEEP(300);\n' | "$sb/r1" -u root -BN >/dev/null 2>&1 &
   locker=$!
   sleep 2
else
   act r1 "SET GLOBAL super_read_only=0; SET sql_log_bin=0; INSERT INTO lab.t VALUES (700); SET GLOBAL super_read_only=1"
fi
act p "INSERT INTO lab.t VALUES (700)"
wait_until 30 has_row r2 700
check "r2 applied row 700" "r2 is now ahead of r1 in APPLIED transactions" "rows with id=700 on r2" "$(rows r2 700)" 1

step "r2 stops receiving, then commit row 701" "From here only r1 can acknowledge."
act r2 "STOP REPLICA IO_THREAD"
act p "INSERT INTO lab.t VALUES (701)"; rc=$?
check "Commit 701 succeeded" "the client has now been promised this row" "exit code of the INSERT" $rc 0
acked=$(p "SELECT @@global.gtid_executed" | sed 's/\\n//g')
check "The primary did not fall back to async" "so the promise was made under full semi-sync" "Rpl_semi_sync_source_status" "$(status p Rpl_semi_sync_source_status)" ON
has_all() { [ "$($1 "SELECT GTID_SUBSET('$acked', @@global.gtid_executed)")" = 1 ]; }
received_all() { [ "$($1 "SELECT GTID_SUBSET('$acked', CONCAT_WS(',', @@global.gtid_executed, (SELECT RECEIVED_TRANSACTION_SET FROM performance_schema.replication_connection_status)))")" = 1 ]; }
yn() { "$@" && echo yes || echo no; }
check "r1 holds every acknowledged transaction in its relay log" "r1 is the only replica that can still deliver row 701" "r1 received all acknowledged GTIDs" "$(yn received_all r1)" yes
check "r2 never received row 701" "promoting r2 as it is would lose the row" "r2 received all acknowledged GTIDs" "$(yn received_all r2)" no

step "Primary dies" "Waiting up to 30 seconds to see whether orchestrator promotes anyone."
kill_primary
new=
end=$((SECONDS + 30))
while [ $SECONDS -lt $end ] && [ -z "$new" ]; do
   writable r1 && new=r1; writable r2 && new=r2; sleep 1
done
if [ $mode = lock ]; then
   check "No replica was promoted while r1's apply was locked" "data is safe, but there is no primary: writes are DOWN" "writable replica after 30 seconds" "${new:-nobody}" nobody
   step "Release the lock"
   r1 "KILL $(r1 "SELECT id FROM information_schema.processlist WHERE info='SELECT SLEEP(300)'")"
   wait $locker 2>/dev/null
   wait_failover
   check "r1 was promoted" "it applied the relay log as soon as the lock was gone" "promoted replica" "$new" r1
   wait_until 60 has_all r2
   for r in r1 r2; do check "$r has every acknowledged transaction" "no promise to the client was broken" "$r applied all acknowledged GTIDs" "$(yn has_all $r)" yes; done
   finish "A temporary apply stall delayed failover but lost nothing." "The outage lasts as long as the stall (tested for about 30 seconds)."
else
   check "HAZARD: r2 was promoted although r1 holds more" "orchestrator compares what was APPLIED, not what was received" "promoted replica" "${new:-nobody}" r2
   sleep 10
   r1_port=$(r1 'SELECT PORT FROM performance_schema.replication_connection_configuration')
   check "r1 was moved under r2" "moving it discards r1's unapplied relay log" "port r1 replicates from (r2's port)" "$r1_port" "$(r2 'SELECT @@port')"
   check "DATA LOSS: the new primary lacks an acknowledged transaction" "the client was told row 701 committed" "r2 has all acknowledged GTIDs" "$(yn has_all r2)" no
   check "DATA LOSS: r1 no longer has it either" "its relay log copy is gone" "r1 received all acknowledged GTIDs" "$(yn received_all r1)" no
   finish "Row 701 was acknowledged to the client and is on neither surviving replica." \
      "The only copy left is on the dead primary: do not wipe it before extracting the row."
fi
