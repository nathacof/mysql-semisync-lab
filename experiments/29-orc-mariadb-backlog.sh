#!/usr/bin/env bash
# A failover on MariaDB while both replicas are still applying: do the rows they received survive?
# Usage: 29-orc-mariadb-backlog.sh default|wait-120 [12.3|10.11]
#   default    Orchestrator gives the replicas 10 seconds to catch up
#   wait-120   InstanceBulkOperationsWaitTimeoutSeconds = 120
# Uses ProxySQL's version of Orchestrator, 4.32.1. ORC_COMMIT picks another commit of it.
# BREAK=nofault: the replicas are not slow. Nothing is lost then, so "default" must end in FAILURES.
# Starts its own three MariaDB servers and deletes them at the end. It doesn't touch the MySQL sandbox.
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/orc-lib.sh"
source "$(dirname "$0")/mariadb-lib.sh"
mode=${1:-} version=${2:-12.3}
case $mode in default) limit=10 ;; wait-120) limit=120 ;; *) die "usage: $0 default|wait-120 [12.3|10.11]" ;; esac
export ORC_VERSION=proxysql ORC_NAME="ProxySQL/orchestrator ${ORC_COMMIT:-eb00eab1, version 4.32.1}"
export ORC_EXTRA="\"DelayMasterPromotionIfSQLThreadNotUpToDate\": false, \"UseSuperReadOnly\": false, \"InstanceBulkOperationsWaitTimeoutSeconds\": $limit"
intro "Do received rows survive a failover on MariaDB? ($mode, MariaDB $version)" <<TXT
Question: both replicas have received everything and need about 40 seconds to apply it. The primary dies. What is left?
Setup:    one MariaDB primary and two replicas with GTID. Orchestrator does the failover, with no hooks.
          It waits up to $limit seconds for the replicas to apply what they have.
Steps:    40 updates and row 11 on the primary; check that both replicas received all of it; kill the primary;
          45 seconds after the promotion, count what each replica has.
TXT
mariadb_servers "$version" p r1 r2
export SB=$sb
trap 'bash "$ORCH" stop >/dev/null; mariadb_stop' EXIT
bash "$ORCH" start --no-semi-sync || die "could not start orchestrator"
orc_config
note "InstanceBulkOperationsWaitTimeoutSeconds = $limit    (the default is 10)"

step "Give both replicas a backlog of about 40 seconds"
slow="@@global.server_id IN (2, 3)"; [ "${BREAK:-}" != nofault ] || { slow=0; note "BREAK=nofault: the replicas are not slow."; }
note "p> 40 small updates, each adding 1 to v. Each takes one second to apply on a replica, and no time on the primary"
{ echo "CREATE TABLE lab.slow (id INT PRIMARY KEY, v INT); INSERT INTO lab.slow VALUES (1, 0); SET SESSION binlog_format = STATEMENT;"
  for i in $(seq 40); do echo "UPDATE lab.slow SET v = v + 1 + IF($slow, SLEEP(1), 0) WHERE id = 1;"; done; } | "$sb/p" -u root
act p "INSERT INTO lab.t VALUES (11)"
v() { $1 'SELECT v FROM lab.slow' 2>/dev/null; }
for r in r1 r2; do
   wait_until 20 received_all $r
   check "$r received everything" "so nothing depends on the primary any more" "$r has read all the primary wrote" "$(received_all $r && echo yes || echo no)" yes
   note "$r has applied $(v $r) of 40 updates so far"
done
check "The backlog is real" "a replica that is up to date has nothing to lose" "row 11 applied on r1 and r2" "$(rows r1 11)$(rows r2 11)" 00

step "The primary dies" "Waiting up to 150 seconds for a new one."
kill_mariadb p
t0=$SECONDS new=nobody
while [ $((SECONDS - t0)) -lt 150 ]; do
   writable r1 && { new=r1; break; }; writable r2 && { new=r2; break; }; sleep 1
done
took=$((SECONDS - t0))
sleep 45
for r in r1 r2; do note "$r: $(v $r) of 40 updates, rows with id=11: $(rows $r 11), read_only: $($r 'SELECT @@global.read_only')"; done
echo "SUMMARY mode=$mode mariadb=$(r1 'SELECT VERSION()') orchestrator=${ORC_COMMIT:-4.32.1} promoted=$new seconds=$took updates=$(v r1),$(v r2) row11=$(rows r1 11),$(rows r2 11) record: $(recovery)"
check "A replica was promoted" "the result below comes from a finished failover" "a replica became writable within 150 seconds" "$([ $new = nobody ] && echo no || echo yes)" yes
if [ $mode = default ]; then
   check "DATA LOSS: row 11 is on neither replica" "both had received it before the primary died" "rows with id=11 on r1 and r2" "$(rows r1 11)$(rows r2 11)" 00
   check "DATA LOSS: updates are missing on both" "both had received all 40" "each replica has fewer than 40 updates" "$([ "$(v r1)" -lt 40 ] && [ "$(v r2)" -lt 40 ] && echo yes || echo no)" yes
   finish "Orchestrator stopped both threads when its 10 seconds were over, then started one. MariaDB deleted the relay logs." \
      "After the failover, r1 has $(v r1) of 40 updates and r2 has $(v r2)."
else
   check "The new primary has row 11" "it had time to apply everything it had received" "rows with id=11 on the new primary" "$([ $new = nobody ] || rows $new 11)" 1
   check "The new primary has all 40 updates" "nothing was deleted" "updates on the new primary" "$([ $new = nobody ] || v $new)" 40
   finish "With a longer limit nothing was lost. The failover took $took seconds, because it waited for the backlog."
fi
