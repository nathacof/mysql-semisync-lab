#!/usr/bin/env bash
# Lab stand-in for a PostMasterFailoverProcesses hook that turns semi-sync on.
# Usage: post-failover.sh SANDBOX NEW_PRIMARY_PORT MODE
#   set    semi-sync only (orchestrator already made the node writable)
#   gated  apply the backlog, semi-sync, THEN open writes (needs ApplyMySQLPromotionAfterMasterFailover=false)
#          exits non-zero, leaving writes closed, if APPLY_LIMIT seconds (default 120) are not enough
#   gated-nowait  as gated but skips the wait: it LOSES acknowledged rows. For experiment 21 only.
#   fail   exit non-zero without doing anything
set -euo pipefail
sb=$1 port=$2 mode=$3
sleep "${HOOK_DELAY:-15}"      # stands in for slow calls to other systems
[ "$mode" != fail ] || { echo "hook failed on purpose" >&2; exit 1; }
for n in r1 r2; do
   [ "$("$sb/$n" -u root -BN -e 'SELECT @@port')" != "$port" ] || node=$n
done
sql() { "$sb/$node" -u root -e "$1"; }
if [ "$mode" = gated ]; then
   # RESET REPLICA ALL throws away the relay log, so apply everything received first. This must come
   # before semi-sync is turned on, or the applier waits for replicas this server does not have yet.
   sql "STOP REPLICA IO_THREAD; START REPLICA SQL_THREAD"
   got=$("$sb/$node" -u root -BN -e "SELECT WAIT_FOR_EXECUTED_GTID_SET(received_transaction_set, ${APPLY_LIMIT:-120})
      FROM performance_schema.replication_connection_status WHERE CHANNEL_NAME = ''")
   [ "$got" = 0 ] || { echo "REFUSED: $node has not applied everything it received; writes stay closed" >&2; exit 1; }
fi
sql "SET GLOBAL rpl_semi_sync_replica_enabled=0; SET GLOBAL rpl_semi_sync_source_enabled=1"
if [ "$mode" = gated ] || [ "$mode" = gated-nowait ]; then
   sql "STOP REPLICA; RESET REPLICA ALL; SET GLOBAL read_only=0"
fi
