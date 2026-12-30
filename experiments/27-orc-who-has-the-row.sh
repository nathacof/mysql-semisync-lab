#!/usr/bin/env bash
# After a failover, who still has the row that a client was promised?
# Usage: 27-orc-who-has-the-row.sh broken|slow|both-slow percona|proxysql|openark [delay]
#   broken     only r1 received the row, and its applier has stopped with an error
#   slow       only r1 received the row, and its applier works but is about 40 seconds behind
#   both-slow  both replicas received the row, and both are about 40 seconds behind
#   delay      sets DelayMasterPromotionIfSQLThreadNotUpToDate to true. Without it, the default, false
# openark is the original project's last release, 3.2.6. It can't read MySQL 8.4, so run it with MYSQL_SERIES=8.0
# (and run setup.sh with the same setting first). It knows only MySQL's older semi-sync names, so the script first
# rebuilds the servers with those.
# BREAK=nofault leaves the fault out. No row is lost then, so the run must end in FAILURES.
# DELETES AND REBUILDS the sandbox when it ends.
c=${1:-} build=${2:-} setting=${3:-default}
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/orc-lib.sh"
usage="usage: $0 broken|slow|both-slow percona|proxysql|openark [delay]"
case $c in
   broken)    who="Only r1 received row 701, and r1's applier has stopped with a duplicate key error." ;;
   slow)      who="Only r1 received row 701. r1's applier works, but is about 40 seconds behind." ;;
   both-slow) who="Both replicas received row 701, and both are about 40 seconds behind." ;;
   *) die "$usage" ;;
esac
case $build in
   percona)  export ORC_NAME="percona/orchestrator ${ORC_COMMIT:-63daf1c3}" ;;
   proxysql) export ORC_NAME="ProxySQL/orchestrator ${ORC_COMMIT:-eb00eab1, version 4.32.1}" ;;
   openark)  export ORC_NAME="openark/orchestrator ${ORC_COMMIT:-3.2.6}"
             [ "$MYSQL_SERIES" = 8.0 ] || die "openark/orchestrator 3.2.6 needs MySQL 8.0: set MYSQL_SERIES=8.0 for setup.sh and for this script"
             export SEMISYNC_NAMES=old ;;
   *) die "$usage" ;;
esac
case $setting in default) delay=false ;; delay) delay=true ;; *) die "$usage" ;; esac
nofault=; [ "${BREAK:-}" != nofault ] || nofault=1
export ORC_VERSION=$build ORC_EXTRA="\"DelayMasterPromotionIfSQLThreadNotUpToDate\": $delay"

intro "Who has row 701 after the failover? ($c, $build, $setting)" <<TXT
Question: the client was told that row 701 is safe. The primary dies. Which server still has the row?
Setup:    one primary and two replicas with lossless semi-sync. Orchestrator does the failover, with no hooks.
Fault:    $who
Steps:    commit row 701; kill the primary; wait for a new one; then look for the row on both replicas,
          in the table and in the relay log.
TXT
[ -z "$nofault" ] || note "BREAK=nofault: the fault is left out, so this run must end in FAILURES."
if [ $build = openark ]; then
   step "Rebuild the servers with MySQL's older semi-sync names" \
      "Version 3.2.6 knows only those. With the newer names it promotes a replica, but can't open it for writes."
   bash "$LABDIR/teardown.sh" >/dev/null && bash "$LABDIR/setup.sh" >/dev/null || die "rebuild failed; run setup.sh by hand to see why"
fi
orc_up

# Has NODE received row 701, applied or not?
received() { [ "$($1 "SELECT GTID_SUBSET('$g', CONCAT_WS(',', @@global.gtid_executed, (SELECT RECEIVED_TRANSACTION_SET FROM performance_schema.replication_connection_status WHERE CHANNEL_NAME='')))")" = 1 ] && echo yes || echo no; }
applied_same() { [ "$(r2 "SELECT GTID_SUBSET('$(gtids p)', @@global.gtid_executed)")" = 1 ]; }

step "Prepare the fault"
if [ $c = broken ]; then
   [ -n "$nofault" ] || act r1 "SET GLOBAL super_read_only=0; SET sql_log_bin=0; INSERT INTO lab.t VALUES (700); SET GLOBAL super_read_only=1"
   act p "INSERT INTO lab.t VALUES (700)"
else
   p "CREATE TABLE lab.slow (id INT PRIMARY KEY, v INT); INSERT INTO lab.slow VALUES (1, 0)"
   [ $c = both-slow ] && slow="@@global.read_only" || slow="@@server_id=$(r1 'SELECT @@server_id')"
   [ -z "$nofault" ] || slow=0
   note "p> 40 small updates. Each takes one second to apply on a slow replica, and no time anywhere else"
   { echo "SET SESSION binlog_format = STATEMENT;"
     for i in $(seq 40); do echo "UPDATE lab.slow SET v = v + 1 + IF($slow, SLEEP(1), 0) WHERE id = 1;"; done; } | "$sb/p" -u root 2>/dev/null
fi
if [ $c != both-slow ]; then
   wait_until 30 applied_same || die "r2 did not catch up"
   act r2 "STOP REPLICA IO_THREAD"
fi

step "Commit row 701"
before=$(gtids p)
act p "INSERT INTO lab.t VALUES (701)"
check "The client was told that row 701 is safe" "this is the promise that the failover has to keep" "exit code of the INSERT" $? 0
g=$(p "SELECT GTID_SUBTRACT(@@global.gtid_executed, '$before')" | sed 's/\\n//g')
sleep 3
check "Semi-sync was on" "so the promise was made because a replica had received the row" "$(names Rpl_semi_sync_source_status)" "$(status p Rpl_semi_sync_source_status)" ON
check "r1 received the row" "r1 can still deliver it" "row 701 received by r1" "$(received r1)" yes
check "r1 has not applied it yet" "without this, there is nothing to lose and the test proves nothing" "rows with id=701 on r1" "$(rows r1 701)" 0
[ $c = both-slow ] && want=yes || want=no
check "r2 received the row: $want" "this is what makes the case" "row 701 received by r2" "$(received r2)" $want

step "The primary dies" "Waiting up to 90 seconds for a new one, then 50 more, so that a row which is only late has time to appear."
kill_primary
t0=$SECONDS new=nobody
while [ $((SECONDS - t0)) -lt 90 ]; do
   writable r1 && { new=r1; break; }; writable r2 && { new=r2; break; }; sleep 1
done
took=$((SECONDS - t0))
sleep 50
for r in r1 r2; do note "$r: rows with id=701: $(rows $r 701), received: $(received $r), read_only: $($r 'SELECT @@read_only')"; done
note "Orchestrator's own record: $(recovery)"
where=none
for r in r1 r2; do
   if [ "$(rows $r 701)" = 1 ]; then where="$where $r-table"; elif [ "$(received $r)" = yes ]; then where="$where $r-relay-log"; fi
done
where=${where#none }
echo "SUMMARY case=$c build=$build setting=$setting mysql=$(r1 'SELECT VERSION()') promoted=$new seconds=$took row701=${where// /,} record: $(recovery)"

if [ $c != both-slow ]; then
   check "HAZARD: r2 was promoted, and it never had the row" "Orchestrator chose the replica that had APPLIED more, not the one that had RECEIVED more" "promoted replica" $new r2
   check "HAZARD: the new primary lacks row 701" "the client was promised it" "rows with id=701 on the new primary" "$([ $new = nobody ] || rows $new 701)" 0
   if [ $build = proxysql ]; then
      [ $c = broken ] && want=r1-relay-log || want=r1-table
      check "r1 still has the row" "ProxySQL's version left r1's copy alone, so a person can still get the row back" "where row 701 is" "$where" $want
      finish "The new primary lacks an acknowledged row, but the other replica still has it."
   else
      check "DATA LOSS: the row is on neither replica" "r1 was moved under r2, and that deletes r1's relay log" "where row 701 is" "$where" none
      finish "Row 701 was promised to the client and is on neither surviving replica."
   fi
elif [ $build = proxysql ]; then
   check "A replica was promoted" "the failover has to end" "a replica became writable within 90 seconds" "$([ $new = nobody ] && echo no || echo yes)" yes
   check "The new primary has row 701" "ProxySQL's version waited until the relay log was applied" "rows with id=701 on the new primary" "$([ $new = nobody ] || rows $new 701)" 1
   finish "Nothing was lost. The price is the wait: $took seconds without a primary."
elif [ $setting = delay ]; then
   check "HAZARD: nobody was promoted" "the setting should only delay the promotion" "promoted replica after 90 seconds" $new nobody
   finish "With the delay setting there was no new primary within 90 seconds, although the backlog was only 40."
else
   check "A replica was promoted" "the loss below happens during a failover that looks normal" "a replica became writable within 90 seconds" "$([ $new = nobody ] && echo no || echo yes)" yes
   check "DATA LOSS: the row is on neither replica" "both had received it, and both only needed time to apply it" "where row 701 is" "$where" none
   finish "Both replicas had the row. After the failover, neither does."
fi
