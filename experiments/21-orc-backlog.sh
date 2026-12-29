#!/usr/bin/env bash
# The evidence for "Semi-sync 203": a promotion that does not wait for the relay log backlog.
# Usage: 21-orc-backlog.sh wait|nowait|limit
# SLOW_TRANSACTIONS=n sets the backlog in seconds (default 40); 0 proves the hazard check can fail.
# DELETES AND REBUILDS the sandbox when it ends.
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/orc-lib.sh"
mode=${1:-}
case $mode in
   wait)   title="The hook waits for the backlog, then opens writes"; hookmode=gated;        export APPLY_LIMIT=120 ;;
   nowait) title="The hook opens writes without waiting";             hookmode=gated-nowait; export APPLY_LIMIT=120 ;;
   limit)  title="The backlog is longer than the hook will wait";     hookmode=gated;        export APPLY_LIMIT=5 ;;
   *) die "usage: $0 wait|nowait|limit" ;;
esac
SLOW_TRANSACTIONS=${SLOW_TRANSACTIONS:-40}
export HOOK_DELAY=0
[ -n "$sb" ] || die "no sandbox; run $LABDIR/setup.sh"
export ORC_EXTRA="\"DelayMasterPromotionIfSQLThreadNotUpToDate\": false,
  \"ApplyMySQLPromotionAfterMasterFailover\": false,
  \"PostMasterFailoverProcesses\": [\"bash $LABDIR/hooks/post-failover.sh $sb {successorPort} $hookmode\"]"
intro "$title" <<TXT
Question: a replica acknowledged a row but has not applied it yet. Is it there after failover?
Setup:    lossless semi-sync. Orchestrator's default, DelayMasterPromotionIfSQLThreadNotUpToDate=false.
          hooks/post-failover.sh ($hookmode) opens writes; it waits at most $APPLY_LIMIT seconds when it waits.
Backlog:  $SLOW_TRANSACTIONS transactions that take 1 second each on a replica and no time on the primary.
          They stand in for any slow apply: a large update, a table with no key, a slow disk.
TXT
orc_up

step "Build a backlog on both replicas, then commit one row behind it"
p "CREATE TABLE IF NOT EXISTS lab.slow (id INT PRIMARY KEY, v INT); REPLACE INTO lab.slow VALUES (1, 0)"
# statement-based, so each replica runs the SLEEP itself; only a read-only server sleeps
{ echo "SET SESSION binlog_format = STATEMENT;"
  for ((i = 0; i < SLOW_TRANSACTIONS; i++)); do
     echo "UPDATE lab.slow SET v = v + 1 + IF(@@global.read_only, SLEEP(1), 0) WHERE id = 1;"
  done; } | "$sb/p" -u root || die "could not create the backlog"
act p "INSERT INTO lab.t VALUES (701)"; answered=$?
check "The client is told the row is committed" "a replica has received it, which is all semi-sync promises" "exit code of the INSERT" $answered 0
if [ $SLOW_TRANSACTIONS -gt 0 ]; then
   check "Neither replica has applied it yet" "without a backlog this experiment tests nothing" \
      "rows with id=701 on r1 and r2" "$(rows r1 701) $(rows r2 701)" "0 0"
fi

step "Kill the primary"
kill_primary
start=$SECONDS
either_has_row() { has_row r1 701 || has_row r2 701; }
case $mode in
   wait)
      wait_failover
      note "$new was writable after $((SECONDS - start)) seconds"
      check "The new primary has the row" "the hook applied everything received before it discarded the relay log" \
         "rows with id=701 on $new" "$(rows $new 701)" 1
      finish "Waiting for the backlog keeps the acknowledged row. The price is a slower failover." ;;
   nowait)
      wait_failover
      note "$new was writable after $((SECONDS - start)) seconds"
      note "waiting out the backlog, in case the row is only late"
      sleep $((SLOW_TRANSACTIONS + 10))
      check "HAZARD: the acknowledged row is gone from both replicas" "RESET REPLICA ALL threw away the relay log that held it" \
         "rows with id=701 on r1 and r2" "$(rows r1 701) $(rows r2 701)" "0 0"
      finish "A promotion that does not wait loses a row the client was told was committed." ;;
   limit)
      refused() { grep -q "REFUSED" "$LABDIR/orc/orchestrator.log"; }
      wait_until 60 refused
      check "The hook refused to open writes" "its limit is shorter than the backlog" \
         "REFUSED in the orchestrator log" "$(refused && echo yes || echo no)" yes
      sleep 5
      check "No replica is writable" "an outage, which a person can end; lost rows cannot be undone" \
         "@@read_only on r1 and r2" "$(r1 'SELECT @@global.read_only') $(r2 'SELECT @@global.read_only')" "1 1"
      wait_until $((SLOW_TRANSACTIONS + 30)) either_has_row
      check "The row was safe in a relay log" "it appears once the applier catches up" \
         "some replica has id=701" "$(either_has_row && echo yes || echo no)" yes
      finish "A limit turns a long backlog into a refused promotion, not into lost rows." ;;
esac
