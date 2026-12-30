# Shared by the experiment scripts. Source it; do not run it.
LABDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$LABDIR/env.sh"
sb=$(ls -d "$SANDBOXES"/rsandbox_"${MYSQL_SERIES//./_}"_* 2>/dev/null | tail -1)

p()  { "$sb/p"  -u root -BN -e "$(names "$1")"; }
r1() { "$sb/r1" -u root -BN -e "$(names "$1")"; }
r2() { "$sb/r2" -u root -BN -e "$(names "$1")"; }

# ---- output helpers ---------------------------------------------------------
fail=0 passed=0 failed=0 shown_topology=
rule() { printf '%.0s-' $(seq 78); echo; }
# Scenario header; the text comes from stdin.
intro() {
   echo; rule; echo "SCENARIO: $1"; rule; cat; echo
   echo "Reading the results: PASS means the lab behaved as the check describes."
   echo "Some checks describe a hazard, so their PASS means the hazard was reproduced."
}
step()  { printf '\n== STEP: %s\n' "$1"; shift; [ $# = 0 ] || printf '   %s\n' "$@"; }
note()  { printf '   %s\n' "$@"; }
die()   { echo "ERROR: $*" >&2; exit 1; }
# act NODE SQL: show the statement, then run it on that node (p, r1 or r2).
act()   { printf '   %s> %s\n' "$1" "$2"; "$1" "$2"; }
# check CLAIM WHY MEASURED GOT WANT
check() {
   if [ "$4" = "$5" ]; then
      passed=$((passed + 1)); printf '\n   PASS  %s\n' "$1"
      printf '         Why it matters: %s\n         Measured:       %s = %s (as expected)\n' "$2" "$3" "$4"
   else
      failed=$((failed + 1)); fail=1; printf '\n   FAIL  %s\n' "$1"
      printf '         Why it matters: %s\n         Measured:       %s = %s, but expected %s\n' "$2" "$3" "$4" "$5"
   fi
}
# finish TAKEAWAY_LINE...
finish() {
   echo; rule
   echo "RESULT: $passed checks passed, $failed failed."
   if [ $fail = 0 ]; then echo; echo "What this shows:"; printf '  %s\n' "$@"; echo "EXPERIMENT PASSED"
   else echo "The lab did not behave as described above; do not rely on the conclusions."; echo "FAILURES"; fi
   exit $fail
}

# Print the nodes and semi-sync settings, read from the running servers.
topology() {
   [ -z "$shown_topology" ] || return 0; shown_topology=1
   printf '\nSetup as read from the running sandbox (MySQL %s, GTID replication):\n' "$(p 'SELECT VERSION()')"
   printf '   %-5s %-8s %-6s %-10s %-16s %-17s %s\n' node role port read_only semisync_source semisync_replica sync_relay_log
   local n role
   for n in p r1 r2; do
      role=replica; [ $n != p ] || role=primary
      printf '   %-5s %-8s %-6s %-10s %-16s %-17s %s\n' $n $role $($n 'SELECT @@port, @@read_only, @@rpl_semi_sync_source_enabled, @@rpl_semi_sync_replica_enabled, @@sync_relay_log')
   done
   set -- $(p 'SELECT @@rpl_semi_sync_source_wait_point, @@rpl_semi_sync_source_timeout, @@rpl_semi_sync_source_wait_for_replica_count, @@rpl_semi_sync_source_wait_no_replica, @@sync_binlog, @@innodb_flush_log_at_trx_commit')
   echo "   Primary durability settings:"
   echo "     wait_point=$1            (AFTER_SYNC: wait for a replica BEFORE the row is visible)"
   echo "     timeout=$2 milliseconds       (how long to wait before silently going async)"
   echo "     wait_for_replica_count=$3         (replicas that must acknowledge each commit)"
   echo "     wait_no_replica=$4                (1 = keep waiting even if replicas disconnect)"
   echo "     sync_binlog=$5, innodb_flush_log_at_trx_commit=$6  (1 = flush to disk at every commit)"
}

status()  { $1 "SHOW GLOBAL STATUS LIKE '$2'" | awk '{print $2}'; }
rows()    { $1 "SELECT COUNT(*) FROM lab.t WHERE id=$2"; }
gtids()   { $1 "SELECT @@global.gtid_executed" | sed 's/\\n//g'; }
running() { kill -0 "$1" 2>/dev/null && echo yes || echo no; }
# wait_until <seconds> <command...>
wait_until() {
   local end=$((SECONDS + $1)); shift
   until "$@" >/dev/null 2>&1; do [ $SECONDS -lt $end ] || return 1; sleep 1; done
}
two_replicas() { [ "$(status p Rpl_semi_sync_source_clients)" = 2 ]; }
has_row()      { [ "$(rows $1 $2)" = 1 ]; }

needs_semisync() {
   [ "$(p 'SELECT @@rpl_semi_sync_source_wait_no_replica + 0 = 1 AND @@rpl_semi_sync_source_timeout > 10000' 2>/dev/null)" = 1 ] &&
      [ "$(r1 "SELECT COUNT(*) FROM information_schema.plugins WHERE plugin_name='rpl_semi_sync_source'")" = 1 ] ||
      die "this sandbox was not built for the experiments (setup.sh --plain?); run: bash $LABDIR/teardown.sh && bash $LABDIR/setup.sh"
}

# Refuse to run on a sandbox that is not healthy, then start with an empty table.
preflight() {
   [ -n "$sb" ] || die "no sandbox; run $LABDIR/setup.sh"
   needs_semisync
   r1 "START REPLICA" && r2 "START REPLICA"
   wait_until 30 two_replicas || die "primary does not have 2 semi-sync replicas; rebuild the sandbox"
   p "CREATE DATABASE IF NOT EXISTS lab; CREATE TABLE IF NOT EXISTS lab.t (id INT PRIMARY KEY); DELETE FROM lab.t"
   topology
}

# Rebuild from scratch. Deletes all sandbox data.
rebuild() {
   step "Cleanup: rebuild the sandbox for the next experiment (deletes its data)"
   bash "$LABDIR/teardown.sh" >/dev/null && SEMISYNC_NAMES=new bash "$LABDIR/setup.sh" >/dev/null ||
      die "rebuild failed; run setup.sh by hand to see why"
}

# Stop both replicas receiving, then commit row $1 in the background (it blocks).
blocked_insert() {
   act r1 "STOP REPLICA IO_THREAD"; act r2 "STOP REPLICA IO_THREAD"
   echo "   p> INSERT INTO lab.t VALUES ($1)    (running in the background)"
   p "INSERT INTO lab.t VALUES ($1)" 2>"$LAB/insert.err" & writer=$!
   sleep 3
   check "The commit is waiting" \
      "no replica can receive it, so a lossless primary must not answer the client" \
      "INSERT still running after 3 seconds" "$(running $writer)" yes
}
