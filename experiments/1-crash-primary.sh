#!/usr/bin/env bash
# Kill the primary while a commit waits for an ack. What survives?
source "$(dirname "$0")/lib.sh"
intro "Primary crashes while a commit is waiting for a replica" <<'TXT'
Question: if the client never got an answer, did the transaction happen?
Setup:    lossless semi-sync, 1 primary and 2 replicas.
Steps:    stop both replicas receiving; commit (it blocks); kill -9 the primary;
          let it restart and see which nodes have the row.
TXT
preflight
trap 'r1 "START REPLICA IO_THREAD"; r2 "START REPLICA IO_THREAD"' EXIT 2>/dev/null

step "Commit while neither replica is receiving"
blocked_insert 100

step "Crash the primary (mysqld_safe restarts it)"
old_pid=$(cat "$sb"/primary/data/*.pid)
echo "   kill -9 $old_pid"
kill -9 "$old_pid"
wait $writer; rc=$?
check "The client got an error, not a success" "the server must never claim success without an acknowledgment" \
   "INSERT failed" "$([ $rc -ne 0 ] && echo yes || echo no)" yes
note "The client saw: $(cat "$LAB/insert.err")"
restarted() { [ "$(cat "$sb"/primary/data/*.pid)" != "$old_pid" ] && p "SELECT 1"; }
wait_until 60 restarted || die "primary did not come back"

step "Look at each node after crash recovery"
check "The primary has the row anyway" "it was already in the binary log, so recovery committed it" "rows with id=100 on p" "$(rows p 100)" 1
for r in r1 r2; do check "$r does not have the row" "it was never sent" "rows with id=100 on $r" "$(rows $r 100)" 0; done

step "Reconnect the replicas"
act r1 "START REPLICA IO_THREAD"; act r2 "START REPLICA IO_THREAD"
wait_until 90 has_row r1 100; wait_until 90 has_row r2 100
for r in r1 r2; do check "The row reached $r" "the failed commit is now replicated everywhere" "rows with id=100 on $r" "$(rows $r 100)" 1; done
finish "An error at COMMIT means 'outcome unknown', not 'failed'." \
   "Applications must make retries safe."
