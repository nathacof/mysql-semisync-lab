#!/usr/bin/env bash
# MySQL alone, with no failover tool: does a replica keep rows that it has received, when both of its threads stop?
# The same steps as "28-mariadb-forgets.sh both-stopped", so that the two can be compared.
# Usage: 31-mysql-remembers.sh both-stopped|repointed
#   both-stopped  stop both replication threads, then start the one that applies
#   repointed     the same, but in between r1 is told to follow r2, as a failover tool does. MySQL deletes the relay log
source "$(dirname "$0")/lib.sh"
mode=${1:-}
case $mode in both-stopped|repointed) ;; *) die "usage: $0 both-stopped|repointed" ;; esac
intro "Does a MySQL replica keep what it has received? ($mode)" <<TXT
Question: a replica has received a row but not applied it, and the primary is gone. Is the row safe?
Setup:    1 primary and 2 replicas with GTID replication. Only r1 matters here. No failover tool.
Steps:    stop applying on r1; commit row 11; check that r1 received it; kill the primary;
          stop both threads on r1; start only the one that applies ($mode).
TXT
preflight
received() { [ "$(r1 "SELECT GTID_SUBSET('$(gtids p)', CONCAT_WS(',', @@global.gtid_executed, (SELECT RECEIVED_TRANSACTION_SET FROM performance_schema.replication_connection_status WHERE CHANNEL_NAME='')))")" = 1 ]; }
threads()  { "$sb/r1" -u root -e "SHOW REPLICA STATUS\G" | awk '/Replica_(IO|SQL)_Running:/ {printf "%s %s  ", $1, $2}'; }
check "r1 uses GTIDs to find its position" "MariaDB forgets only in that mode, so the comparison needs it here too" "auto_position on r1" \
   "$(r1 "SELECT AUTO_POSITION FROM performance_schema.replication_connection_configuration WHERE CHANNEL_NAME=''")" 1

step "r1 receives row 11 but doesn't apply it"
act r1 "STOP REPLICA SQL_THREAD"
act p "INSERT INTO lab.t VALUES (11)"
wait_until 20 received
check "r1 received the row" "it is in the relay log on r1's disk" "r1 has everything the primary committed" "$(received && echo yes || echo no)" yes
check "r1 has not applied it" "otherwise there is nothing to forget" "rows with id=11 on r1" "$(rows r1 11)" 0

step "The primary dies"
pid=$(cat "$sb"/primary/data/*.pid); safe=$(ps -o ppid= -p "$pid" | tr -d ' ')
ps -o args= -p "$safe" | grep -q mysqld_safe || die "parent of mysqld is not mysqld_safe; not killing it"
echo "   kill -9 mysqld (pid $pid) and its supervisor mysqld_safe (pid $safe), so it stays down"
kill -9 "$safe" "$pid"; sleep 2
check "The primary is gone" "r1 must have no way to fetch the row again" "the primary answers" "$(p 'SELECT 1' >/dev/null 2>&1 && echo yes || echo no)" no

step "Stop both threads on r1, then start the one that applies"
act r1 "STOP REPLICA"
note "r1: $(threads)"
[ $mode != repointed ] || act r1 "CHANGE REPLICATION SOURCE TO SOURCE_PORT=$(r2 'SELECT @@port')"
act r1 "START REPLICA SQL_THREAD"
wait_until 10 has_row r1 11
note "r1: $(threads)"
row=$(rows r1 11)
echo "SUMMARY mode=$mode mysql=$(r1 'SELECT VERSION()') row11=$row"
if [ $mode = both-stopped ]; then
   check "The row was applied" "MySQL kept the relay log through the full stop" "rows with id=11 on r1" "$row" 1
   take="MySQL keeps what a replica has received when both of its threads stop. MariaDB with GTID deletes it: see experiment 28."
else
   check "The received row is gone" "MySQL deletes the relay log when a replica changes its primary, and r2's copy can't be fetched while only the applying thread runs" "rows with id=11 on r1, 10 seconds later" "$row" 0
   take="Pointing a MySQL replica at another primary deletes what it had received and not applied."
fi
rebuild
finish "$take"
