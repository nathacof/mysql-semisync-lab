#!/usr/bin/env bash
# Orchestrator fails over a dead primary. Is the new primary still semi-sync?
# Usage: 6-orc-failover.sh [--no-semi-sync]    (DetectSemiSyncEnforcedQuery empty)
# DELETES AND REBUILDS the sandbox when it ends.
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/orc-lib.sh"
mode=${1:-}
[ -z "$mode" ] || [ "$mode" = --no-semi-sync ] || die "usage: $0 [--no-semi-sync]"
managed="orchestrator manages semi-sync (DetectSemiSyncEnforcedQuery = \"select 1\")"
[ -z "$mode" ] || managed="orchestrator does NOT manage semi-sync (the default: empty query)"
intro "Orchestrator fails over a dead primary" <<TXT
Question: after automatic failover, is the data safe and is the new primary still lossless?
Setup:    lossless semi-sync; $managed.
Steps:    commit a row; kill the primary; wait for orchestrator; test the new primary;
          then restart the old primary.
TXT
orc_up $mode

step "Commit a row, then kill the primary"
act p "INSERT INTO lab.t VALUES (600)"
kill_primary
start=$SECONDS
wait_failover
note "orchestrator promoted $new after about $((SECONDS - start))s"

step "Examine the new primary"
check "The acknowledged row survived" "the client was told it committed" "rows with id=600 on $new" "$(rows $new 600)" 1
want=1; [ -z "$mode" ] || want=0
if [ -z "$mode" ]; then claim="The new primary waits for acknowledgments"; why="orchestrator turned semi-sync on before opening writes"
else claim="HAZARD: the new primary does not wait for any replica"; why="nothing turned semi-sync on, and no error is raised"; fi
check "$claim" "$why" "@@rpl_semi_sync_source_enabled on $new" "$($new 'SELECT @@global.rpl_semi_sync_source_enabled')" $want
repointed() { [ "$($new 'SHOW REPLICAS' | wc -l)" = 1 ]; }
wait_until 60 repointed
check "The other replica follows the new primary" "without it there is no second copy of new writes" "replicas connected to $new" "$($new 'SHOW REPLICAS' | wc -l)" 1

step "Stop the remaining replica, then try to commit" "This shows whether commits really depend on a replica."
act $other "STOP REPLICA IO_THREAD"
echo "   $new> INSERT INTO lab.t VALUES (601)    (running in the background)"
$new "INSERT INTO lab.t VALUES (601)" & writer=$!
sleep 12
if [ -z "$mode" ]; then
   check "The commit waits" "the new primary is still lossless" "INSERT still running after 12 seconds" "$(running $writer)" yes
   act $other "START REPLICA IO_THREAD"; wait $writer
else
   check "HAZARD: the commit returned with only one copy of the data" "the cluster silently became asynchronous" "INSERT still running after 12 seconds" "$(running $writer)" no
fi

step "The old primary comes back" "Orchestrator tried to make it read-only while it was dead, and could not."
"$sb/primary/start" >/dev/null
sleep 15
check "HAZARD: the old primary is writable" "nothing fenced it; this is the job of STONITH" "@@read_only on old primary" "$(p 'SELECT @@global.read_only')" 0
echo "   old primary> INSERT INTO lab.t VALUES (602)    (running in the background)"
p "INSERT INTO lab.t VALUES (602)" 2>/dev/null & stale=$!
sleep 10
check "A write to the old primary hangs" "only because no replica is left to acknowledge it; this is luck, not fencing" "INSERT still running after 10 seconds" "$(running $stale)" yes
if [ -z "$mode" ]; then
   finish "Failover kept the acknowledged row and the new primary stayed lossless." "The old primary still needs fencing."
else
   finish "Failover kept the row, but the new primary is asynchronous." "Set DetectSemiSyncEnforcedQuery or enable semi-sync in a hook. The old primary still needs fencing."
fi
