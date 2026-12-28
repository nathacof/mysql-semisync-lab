#!/usr/bin/env bash
# Positive and negative tests of lossless semi-sync on the running sandbox.
set -uo pipefail
source "$(dirname "$0")/experiments/lib.sh"
[ -n "$sb" ] || die "no sandbox; run setup.sh"
needs_semisync

intro "Is this sandbox really lossless?" <<'TXT'
Question: do the settings give lossless semi-sync, and does the server behave that way?
Setup:    1 primary (p) and 2 replicas (r1, r2) on this machine, from setup.sh.
Steps:    check settings; commit with all replicas up, one down, and both down;
          then repeat "both down" with AFTER_COMMIT to see what lossless protects against.
TXT
restore() {
   r1 "START REPLICA IO_THREAD" 2>/dev/null
   r2 "START REPLICA IO_THREAD" 2>/dev/null
   p "SET GLOBAL rpl_semi_sync_source_wait_point='AFTER_SYNC'" 2>/dev/null
}
trap restore EXIT
var()     { $1 "SELECT @@global.$2"; }
catch_up() { $1 "SELECT WAIT_FOR_EXECUTED_GTID_SET('$(gtids p)', 30)" >/dev/null; }
setting() {  # NODE VARIABLE WANT WHY
   check "$2 on $1 is $3" "$4" "@@global.$2 on $1" "$(var $1 $2)" "$3"
}
topology

step "Check each setting that lossless semi-sync depends on"
setting p rpl_semi_sync_source_wait_point AFTER_SYNC "other sessions must not see a row before a replica has it"
setting p rpl_semi_sync_source_timeout 4294967295 "after the timeout the primary silently stops waiting (default: 10 seconds)"
setting p rpl_semi_sync_source_wait_no_replica 1 "losing every replica must block writes, not switch to async"
setting p sync_binlog 1 "the binary log must be on disk before it is sent"
setting p innodb_flush_log_at_trx_commit 1 "committed rows must survive a crash of the primary"
for r in r1 r2; do
   setting $r rpl_semi_sync_replica_enabled 1 "only semi-sync replicas send acknowledgments"
   setting $r sync_relay_log 1 "an acknowledged transaction should be on the replica's disk"
   setting $r super_read_only 1 "stray local writes on a replica create errant GTIDs"
done
check "Both replicas are connected as semi-sync replicas" \
   "either one can acknowledge a commit" "Rpl_semi_sync_source_clients" "$(status p Rpl_semi_sync_source_clients)" 2

no_tx_before=$(status p Rpl_semi_sync_source_no_tx)
p "CREATE DATABASE IF NOT EXISTS lab; CREATE TABLE IF NOT EXISTS lab.t (id INT PRIMARY KEY); TRUNCATE lab.t"

step "Healthy cluster: a commit reaches both replicas"
act p "INSERT INTO lab.t VALUES (1)"
catch_up r1; catch_up r2
for r in r1 r2; do check "Row 1 arrived on $r" "replication works before we start breaking it" "rows with id=1 on $r" "$(rows $r 1)" 1; done

step "One replica down: commits should continue" "Only 1 acknowledgment is required, and r2 can give it."
act r1 "STOP REPLICA IO_THREAD"
echo "   p> INSERT INTO lab.t VALUES (2)"
timeout 15 "$sb/p" -u root -e "INSERT INTO lab.t VALUES (2)"
check "The commit returned" "losing one of two replicas must not stop writes" "exit code of the INSERT (0 = success)" $? 0

# $1 = row id, $2 = rows we expect other sessions to see while unacknowledged
both_down() {
   act r1 "STOP REPLICA IO_THREAD"; act r2 "STOP REPLICA IO_THREAD"
   echo "   p> INSERT INTO lab.t VALUES ($1)    (running in the background)"
   p "INSERT INTO lab.t VALUES ($1)" & local writer=$!
   note "waiting 12 seconds, longer than the 10 second default semi-sync timeout"
   sleep 12
   check "The commit is still waiting" "it did not give up and fall back to async" "INSERT still running" "$(running $writer)" yes
   check "Another session sees $2 copies of the unacknowledged row" "$3" "rows with id=$1 on the primary" "$(rows p $1)" "$2"
   act r2 "START REPLICA IO_THREAD"
   wait $writer; check "The commit completed once a replica returned" "writes resume by themselves" "exit code of the INSERT" $? 0
   check "The row is now visible" "it is acknowledged, so it is safe to show" "rows with id=$1 on the primary" "$(rows p $1)" 1
}

step "Both replicas down with AFTER_SYNC (lossless)"
both_down 3 0 "lossless: nobody may read data that exists only on the primary"

step "Contrast: the same with AFTER_COMMIT (not lossless)"
act r1 "START REPLICA IO_THREAD"
act p "SET GLOBAL rpl_semi_sync_source_wait_point='AFTER_COMMIT'"
both_down 4 1 "HAZARD: readers can act on a row that no replica has"

step "The primary never fell back to asynchronous replication"
check "No commit was acknowledged without a replica" "any increase means a gap in the guarantee" \
   "increase in Rpl_semi_sync_source_no_tx" $(( $(status p Rpl_semi_sync_source_no_tx) - no_tx_before )) 0
check "Semi-sync is still active" "OFF means the primary is running async" \
   "Rpl_semi_sync_source_status" "$(status p Rpl_semi_sync_source_status)" ON
finish "The settings are lossless and the server behaves that way." \
   "The price: with both replicas down, writes hang."
