#!/usr/bin/env bash
# PreFailoverProcesses hook: refuse to fail over while any replica holds
# transactions it has received but not applied. Exit non-zero = abort.
# usage: pre-failover-check.sh SANDBOX_DIR LOG_FILE    (orchestrator sets ORC_*)
# It fails closed: a replica that is missing or cannot be asked counts as unsafe.
sb=$1 log=$2 DRAIN=${DRAIN:-10}
say() { echo "$(date -Iseconds) $*" >>"$log"; }
abort() { say "ABORT: $*"; exit 1; }
q() { timeout 5 "$1" -u root -BNr -e "$2" 2>/dev/null; }
say "start: failed=$ORC_FAILED_HOST:$ORC_FAILED_PORT replicas=[$ORC_REPLICA_HOSTS] count=$ORC_COUNT_REPLICAS"
IFS=, read -ra hosts <<<"$ORC_REPLICA_HOSTS"
[ ${#hosts[@]} -gt 0 ] && [ ${#hosts[@]} = "$ORC_COUNT_REPLICAS" ] || abort "replica list is incomplete"
nodes=()
for h in "${hosts[@]}"; do
   node=
   for n in r1 r2; do [ "$(q "$sb/$n" 'SELECT @@port')" != "${h##*:}" ] || node=$n; done
   [ -n "$node" ] || abort "cannot reach replica $h"
   # stop receiving first, so that what has been received cannot change under us
   q "$sb/$node" 'STOP REPLICA IO_THREAD' || abort "cannot stop the receiver on $node"
   nodes+=("$node")
done
pending() {
   q "$sb/$1" "SELECT GTID_SUBTRACT(RECEIVED_TRANSACTION_SET, @@GLOBAL.gtid_executed)
               FROM performance_schema.replication_connection_status WHERE CHANNEL_NAME = ''"
}
for node in "${nodes[@]}"; do
   for _ in $(seq "$DRAIN"); do
      left=$(pending "$node") || abort "cannot ask $node"
      [ -n "$left" ] || break
      sleep 1
   done
   [ -z "$left" ] || abort "$node has received but not applied: $left"
   say "$node: everything received is applied"
done
say "OK: safe to repoint"
