#!/usr/bin/env bash
# Lab stand-in for a PostMasterFailoverProcesses hook that turns semi-sync on.
# Usage: post-failover.sh SANDBOX NEW_PRIMARY_PORT MODE
#   set    semi-sync only (orchestrator already made the node writable)
#   gated  semi-sync, THEN open writes (needs ApplyMySQLPromotionAfterMasterFailover=false)
#   fail   exit non-zero without doing anything
set -euo pipefail
sb=$1 port=$2 mode=$3
sleep "${HOOK_DELAY:-15}"      # stands in for slow calls to other systems
[ "$mode" != fail ] || { echo "hook failed on purpose" >&2; exit 1; }
for n in r1 r2; do
   [ "$("$sb/$n" -u root -BN -e 'SELECT @@port')" != "$port" ] || node=$n
done
sql() { "$sb/$node" -u root -e "$1"; }
sql "SET GLOBAL rpl_semi_sync_replica_enabled=0; SET GLOBAL rpl_semi_sync_source_enabled=1"
if [ "$mode" = gated ]; then
   sql "STOP REPLICA; RESET REPLICA ALL; SET GLOBAL read_only=0"
fi
