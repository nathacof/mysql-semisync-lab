#!/usr/bin/env bash
# Primary dies mid-commit, r1 is promoted, the old primary returns diverged.
# DELETES AND REBUILDS the sandbox when it ends.
source "$(dirname "$0")/lib.sh"
intro "Manual failover, then the old primary returns" <<'TXT'
Question: can a crashed primary simply rejoin after another node took over?
Setup:    lossless semi-sync; failover done by hand (no orchestrator).
Steps:    block a commit; kill the primary for good; promote r1; write to r1;
          restart the old primary and compare GTID sets.
          The sandbox is rebuilt at the end.
TXT
preflight
trap rebuild EXIT

step "Commit while neither replica is receiving"
blocked_insert 300

step "Primary dies and stays dead"
pid=$(cat "$sb"/primary/data/*.pid)
safe=$(ps -o ppid= -p "$pid" | tr -d ' ')
ps -o args= -p "$safe" | grep -q mysqld_safe || die "parent of mysqld is not mysqld_safe; not killing it"
echo "   kill -9 mysqld (pid $pid) and mysqld_safe (pid $safe)"
kill -9 "$safe" "$pid"
wait $writer
sleep 5
check "The primary is down" "the failover must not have two primaries" "primary answers queries" "$(p 'SELECT 1' >/dev/null 2>&1 && echo yes || echo no)" no

step "Promote r1 and point r2 at it"
r1_port=$(r1 "SELECT @@port")
act r1 "STOP REPLICA; RESET REPLICA ALL"
act r1 "SET GLOBAL rpl_semi_sync_replica_enabled=0; SET GLOBAL rpl_semi_sync_source_enabled=1"
act r1 "SET GLOBAL super_read_only=0; SET GLOBAL read_only=0"
act r2 "STOP REPLICA; CHANGE REPLICATION SOURCE TO SOURCE_HOST='127.0.0.1', SOURCE_PORT=$r1_port; START REPLICA"
r2_attached() { [ "$(status r1 Rpl_semi_sync_source_clients)" = 1 ]; }
wait_until 60 r2_attached || die "r2 did not attach to r1"
act r1 "INSERT INTO lab.t VALUES (301)"
check "The new primary accepts writes" "r2 acknowledges them, so service is restored" "exit code of the INSERT" $? 0

step "The old primary comes back"
"$sb/primary/start" >/dev/null || die "old primary did not start"
act p "SET GLOBAL super_read_only=1"   # fence it at once
errant=$(r1 "SELECT GTID_SUBTRACT('$(gtids p)', '$(gtids r1)')")
note "Transactions only the old primary has: $errant"
check "The old primary has an errant transaction" "it can no longer be a clean replica of r1" "extra GTIDs found" "$([ -n "$errant" ] && echo yes || echo no)" yes
check "Row 300 is on the old primary" "crash recovery committed the blocked transaction" "rows with id=300 on old primary" "$(rows p 300)" 1
check "Row 300 is not on the new primary" "it never left the old primary" "rows with id=300 on r1" "$(rows r1 300)" 0
check "Row 301 is not on the old primary" "it was written after the failover" "rows with id=301 on old primary" "$(rows p 301)" 0
check "Row 301 is on r2" "replication works under the new primary" "rows with id=301 on r2" "$(rows r2 301)" 1
finish "Do NOT rejoin this node as it is." "Save its extra transactions if needed, then rebuild it from the new primary."
