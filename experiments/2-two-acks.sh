#!/usr/bin/env bash
# Require 2 acks, then lose one replica.
source "$(dirname "$0")/lib.sh"
intro "Require acknowledgments from both replicas" <<'TXT'
Question: what do we gain and lose by waiting for 2 replicas instead of 1?
Setup:    lossless semi-sync, then wait_for_replica_count raised to 2.
Steps:    stop one replica; commit; observe; bring the replica back.
TXT
preflight
restore() { r1 "START REPLICA IO_THREAD"; p "SET GLOBAL rpl_semi_sync_source_wait_for_replica_count=1"; }
trap restore EXIT

step "Require 2 acknowledgments, then lose r1"
act p "SET GLOBAL rpl_semi_sync_source_wait_for_replica_count=2"
act r1 "STOP REPLICA IO_THREAD"
echo "   p> INSERT INTO lab.t VALUES (200)    (running in the background)"
p "INSERT INTO lab.t VALUES (200)" & writer=$!
sleep 12
check "The commit is waiting although r2 is healthy" "one lost replica now stops all writes" "INSERT still running after 12 seconds" "$(running $writer)" yes
check "The row is not visible on the primary" "it is not acknowledged yet" "rows with id=200 on p" "$(rows p 200)" 0
check "r2 already received and applied it" "the wait is only for the missing replica" "rows with id=200 on r2" "$(rows r2 200)" 1

step "Bring r1 back"
act r1 "START REPLICA IO_THREAD"
wait $writer; check "The commit completed" "two replicas have now acknowledged it" "exit code of the INSERT" $? 0
check "The row is visible" "it is now on all three nodes" "rows with id=200 on p" "$(rows p 200)" 1
finish "Count 2 puts every commit on both replicas," "but losing either replica stops all writes."
