#!/usr/bin/env bash
# The evidence for "Semi-sync 201": the primary that came back.
# Usage: 15-crashed-primary.sh [inject|reset]
#   (no mode)  plug the old primary back in, watch it break, rebuild it with clone
#   inject     "fix" the errant GTID with an empty transaction on the new primary
#   reset      "fix" it by rewriting the old primary's GTID history
# REPAIR_DATA=1 really removes the extra row first, to prove the hazard checks of inject and reset can fail.
# DELETES AND REBUILDS the sandbox when it ends.
source "$(dirname "$0")/lib.sh"
mode=${1:-}
case $mode in ''|inject|reset) ;; *) die "usage: $0 [inject|reset]" ;; esac
intro "Can a crashed primary be plugged back in?" <<'TXT'
Question: after a manual failover, what does the old primary hold, what does
          replication notice about it, and how is it rebuilt?
Setup:    lossless semi-sync; no orchestrator. The sandbox's option files enable
          semi-sync, so restarted servers read it from there.
TXT
[ -z "$mode" ] || note "Mode $mode: make the GTID sets match without copying any data, then see what that fixed."
preflight
trap rebuild EXIT

field()  { "$sb/$1" -u root -e 'SHOW REPLICA STATUS\G' | sed -n "s/^ *$2: //p"; }
status_of() { echo "$(field $1 Replica_IO_Running)/$(field $1 Replica_SQL_Running)"; }
ids()    { $1 "SELECT GROUP_CONCAT(id ORDER BY id) FROM lab.t"; }
errant_set() { r1 "SELECT GTID_SUBTRACT('$(gtids p)', '$(gtids r1)')"; }
attach() {
   p "SET GLOBAL rpl_semi_sync_replica_enabled=1; CHANGE REPLICATION SOURCE TO SOURCE_HOST='127.0.0.1', SOURCE_PORT=$r1_port, SOURCE_USER='rsandbox', SOURCE_PASSWORD='rsandbox', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1; START REPLICA"
}

step "One row everyone has, then a commit that no replica receives"
act p "INSERT INTO lab.t VALUES (1)"
wait_until 30 has_row r2 1
blocked_insert 2

step "The primary dies; promote r1"
pid=$(cat "$sb"/primary/data/*.pid)
safe=$(ps -o ppid= -p "$pid" | tr -d ' ')
ps -o args= -p "$safe" | grep -q mysqld_safe || die "parent of mysqld is not mysqld_safe; not killing it"
echo "   kill -9 mysqld (pid $pid) and mysqld_safe (pid $safe)"
kill -9 "$safe" "$pid"
wait $writer
r1_port=$(r1 'SELECT @@port')
act r1 "STOP REPLICA; RESET REPLICA ALL; SET GLOBAL rpl_semi_sync_replica_enabled=0; SET GLOBAL rpl_semi_sync_source_enabled=1; SET GLOBAL super_read_only=0; SET GLOBAL read_only=0"
act r2 "STOP REPLICA; CHANGE REPLICATION SOURCE TO SOURCE_PORT=$r1_port; START REPLICA"
r2_attached() { [ "$(status r1 Rpl_semi_sync_source_clients)" = 1 ]; }
wait_until 60 r2_attached || die "r2 did not attach to r1"
act r1 "INSERT INTO lab.t VALUES (3)"

step "The old primary comes back"
# the start script does nothing while the killed processes are still listed
gone() { ! kill -0 "$pid" 2>/dev/null && ! kill -0 "$safe" 2>/dev/null; }
wait_until 60 gone || die "the killed primary is still in the process table"
"$sb/primary/start" >/dev/null || die "old primary did not start"
answers() { p 'SELECT 1'; }
wait_until 60 answers || die "old primary is not answering; see $sb/primary/data/msandbox.err"
check "HAZARD: it is writable" "a client with the old address can still write to it" "@@read_only" "$(p 'SELECT @@read_only')" 0
note "its semi-sync source setting, read from the option file: $(p 'SELECT @@rpl_semi_sync_source_enabled')"
act p "SET GLOBAL super_read_only=1"
errant=$(errant_set)
note "Transactions only the old primary has: $errant"
check "It has an errant transaction" "it can no longer be a clean replica" "extra GTIDs found" "$([ -n "$errant" ] && echo yes || echo no)" yes
binlog=$("$(p 'SELECT @@basedir' | sed 's,/$,,')/bin/mysqlbinlog" --include-gtids="$errant" -vv --base64-output=DECODE-ROWS "$sb"/primary/data/mysql-bin.[0-9]* | grep '^###')
sed 's/^/      /' <<<"$binlog"
check "The extra row can be read from the binary log" "do this before destroying the only copy" "row value 2 present" "$(grep -q '@1=2' <<<"$binlog" && echo yes || echo no)" yes

row_in_binlog() {
   "$("$1" 'SELECT @@basedir' | sed 's,/$,,')/bin/mysqlbinlog" -vv --base64-output=DECODE-ROWS "$sb"/primary/data/mysql-bin.[0-9]* | grep -q '@1=2'
}
if [ -n "$mode" ]; then
   act p "SET GLOBAL rpl_semi_sync_source_enabled=0"
   if [ -n "${REPAIR_DATA:-}" ]; then
      note "REPAIR_DATA: removing row 2 for real, without logging it"
      act p "SET GLOBAL super_read_only=0; SET SESSION sql_log_bin=0; DELETE FROM lab.t WHERE id=2; SET GLOBAL super_read_only=1"
   fi
   if [ $mode = inject ]; then
      step "\"Fix\" it: an empty transaction with the errant name, on the new primary"
      act r1 "SET GTID_NEXT='$errant'; BEGIN; COMMIT; SET GTID_NEXT='AUTOMATIC'"
   else
      step "\"Fix\" it: rewrite the old primary's GTID history to match the new primary"
      act p "SET GLOBAL super_read_only=0; SET GLOBAL read_only=0; RESET BINARY LOGS AND GTIDS; SET GLOBAL gtid_purged='$(gtids r1)'; SET GLOBAL super_read_only=1"
   fi
   check "Subtraction now finds nothing extra" "the only warning there was is gone" "GTIDs only on the old primary" "$(errant_set)" ""
   attach
   act r1 "INSERT INTO lab.t VALUES (4)"
   wait_until 30 has_row p 4
   check "Replication looks healthy" "nothing reports a problem" "IO/SQL threads running" "$(status_of p)" Yes/Yes
   if [ $mode = inject ]; then
      check "HAZARD: the two servers still differ" "changing names moved no data" "ids on old primary / new primary" "$(ids p) / $(ids r1)" "1,2,3,4 / 1,3,4"
   else
      # the new history claims row 3 was already applied here, so the source never sends it
      check "HAZARD: it keeps the extra row AND never receives row 3" "the rewritten history marks row 3 as done on a server that never had it" \
         "ids on old primary / new primary" "$(ids p) / $(ids r1)" "1,2,4 / 1,3,4"
   fi
   if [ $mode = reset ]; then
      check "HAZARD: the binary log no longer holds the extra row" "the record of what was different is destroyed too" \
         "row value 2 present" "$(row_in_binlog p && echo yes || echo no)" no
   fi
   step "Later, a client on the new primary uses id 2"
   act r1 "INSERT INTO lab.t VALUES (2)"
   sql_stopped() { [ "$(field p Replica_SQL_Running)" = No ]; }
   wait_until 30 sql_stopped
   check "HAZARD: replication stops anyway" "the wrong row was there all along" "Last_SQL_Errno" "$(field p Last_SQL_Errno)" 1062
   finish "Matching GTIDs do not mean matching data." "Rebuild the server from a copy of the new primary."
fi

step "Plug it back in anyway"
attach
stuck() { p "SELECT COUNT(*) FROM information_schema.processlist WHERE user='system user' AND state='Waiting for semi-sync ACK from replica'"; }
applier_stuck() { [ "$(stuck)" != 0 ]; }
wait_until 30 applier_stuck
check "HAZARD: it applies nothing" "semi-sync source is still on from the option file, so its applier waits for replicas it does not have" \
   "applier threads waiting for an acknowledgment / rows with id=3" "$(stuck)/$(rows p 3)" 1/0
check "HAZARD: replication status does not show it" "both threads report Yes" "IO/SQL threads running" "$(status_of p)" Yes/Yes
act p "SET GLOBAL rpl_semi_sync_source_enabled=0"
wait_until 30 has_row p 3
check "With that off it catches up and looks healthy" "replication never compares data" "IO/SQL threads running" "$(status_of p)" Yes/Yes
check "HAZARD: the two servers differ" "every dashboard is green and one of them is wrong" "ids on old primary / new primary" "$(ids p) / $(ids r1)" "1,2,3 / 1,3"

step "Later, a client on the new primary uses id 2"
act r1 "INSERT INTO lab.t VALUES (2)"
sql_stopped() { [ "$(field p Replica_SQL_Running)" = No ]; }
wait_until 30 sql_stopped
check "Replication on the old primary stops" "the difference surfaces long after the failover" "Last_SQL_Errno" "$(field p Last_SQL_Errno)" 1062

step "Rebuild it with the clone plugin" "This deletes everything on the old primary."
act r1 "INSTALL PLUGIN clone SONAME 'mysql_clone.so'"
act r1 "CREATE USER clone_lab@'127.0.0.1' IDENTIFIED BY 'clone_lab_only'; GRANT BACKUP_ADMIN ON *.* TO clone_lab@'127.0.0.1'"
act p "STOP REPLICA; SET GLOBAL super_read_only=0; SET GLOBAL read_only=0; INSTALL PLUGIN clone SONAME 'mysql_clone.so'"
act p "SET GLOBAL clone_valid_donor_list='127.0.0.1:$r1_port'"
act p "CLONE INSTANCE FROM clone_lab@'127.0.0.1':$r1_port IDENTIFIED BY 'clone_lab_only'"
rebuilt() { [ "$(rows p 2)" = 1 ] && [ -z "$(errant_set)" ]; }
wait_until 120 rebuilt || die "old primary did not come back from the clone"
act p "SET GLOBAL super_read_only=1; SET GLOBAL rpl_semi_sync_source_enabled=0"
attach
act r1 "INSERT INTO lab.t VALUES (4)"
wait_until 30 has_row p 4
check "No errant transactions remain" "it is a true copy again" "GTIDs only on the old primary" "$(errant_set)" ""
check "The data matches" "compared by rows, not only by GTID" "ids on old primary" "$(ids p)" "$(ids r1)"
check "Replication is running" "it is a working replica" "IO/SQL threads running" "$(status_of p)" Yes/Yes
finish "Green replication status does not mean matching data. Compare GTID sets." \
   "Block writes, read the errant transactions, then rebuild."
