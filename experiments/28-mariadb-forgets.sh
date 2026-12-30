#!/usr/bin/env bash
# MariaDB alone, with no failover tool: when does a replica forget rows that it has received?
# Usage: 28-mariadb-forgets.sh both-stopped|one-running|no-gtid [12.3|10.11]
#   both-stopped  stop both replication threads, then start the one that applies
#   one-running   the same, but the receiving thread is never stopped
#   no-gtid       like both-stopped, with MASTER_USE_GTID=no
# Starts its own two MariaDB servers and deletes them at the end. It doesn't touch the MySQL sandbox.
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/mariadb-lib.sh"
mode=${1:-} version=${2:-12.3}
case $mode in both-stopped|one-running|no-gtid) ;; *) die "usage: $0 both-stopped|one-running|no-gtid [12.3|10.11]" ;; esac
intro "Does a MariaDB replica keep what it has received? ($mode, MariaDB $version)" <<TXT
Question: a replica has received a row but not applied it, and the primary is gone. Is the row safe?
Setup:    one MariaDB primary and one replica. No failover tool.
Steps:    stop applying on the replica; commit row 11; check that the replica received it; kill the primary;
          then start applying again ($mode).
TXT
mariadb_servers "$version" p r1
[ $mode != no-gtid ] || act r1 "STOP REPLICA; CHANGE MASTER TO MASTER_USE_GTID=no; START REPLICA"
note "r1 uses GTID: $(rstatus r1 Using_Gtid)"

step "r1 receives row 11 but doesn't apply it"
act r1 "STOP REPLICA SQL_THREAD"
act p "INSERT INTO lab.t VALUES (11)"
if [ $mode = no-gtid ]; then
   caught_up() { [ "$(rstatus r1 Read_Master_Log_Pos)" = "$(p 'SHOW MASTER STATUS' | awk '{print $2}')" ]; }
else caught_up() { received_all r1; }; fi
wait_until 20 caught_up
check "r1 received the row" "it is in the relay log on r1's disk" "r1 has read everything the primary wrote" "$(caught_up && echo yes || echo no)" yes
check "r1 has not applied it" "otherwise there is nothing to forget" "rows with id=11 on r1" "$(rows r1 11)" 0

step "The primary dies"
kill_mariadb p; sleep 2
note "r1: $(threads r1)"

step "Start applying again on r1"
[ $mode = one-running ] || act r1 "STOP REPLICA"
note "r1: $(threads r1)"
act r1 "START REPLICA SQL_THREAD"
wait_until 10 has_row r1 11
note "r1: $(threads r1)"
echo "SUMMARY mode=$mode mariadb=$(r1 'SELECT VERSION()') row11=$(rows r1 11)"
if [ $mode = both-stopped ]; then
   check "The received row is gone" "with GTID, MariaDB deletes the relay log when a replica starts from a full stop. It expects to fetch the rows again, and the primary is dead" "rows with id=11 on r1, 10 seconds later" "$(rows r1 11)" 0
   finish "Three commands made a replica forget a row it had received: STOP REPLICA SQL_THREAD, STOP REPLICA, START REPLICA SQL_THREAD."
else
   check "The row was applied" "the relay log was still there" "rows with id=11 on r1" "$(rows r1 11)" 1
   if [ $mode = no-gtid ]; then finish "Without GTID, the relay log survives a full stop."
   else finish "While one of the two threads keeps running, MariaDB keeps the relay log."; fi
fi
