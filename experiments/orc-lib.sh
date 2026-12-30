# Shared by the orchestrator experiments. Source after lib.sh.
ORCH="$LABDIR/orchestrator.sh"

orc_up() {   # args are passed to "orchestrator.sh start"
   preflight
   trap 'bash "$ORCH" stop >/dev/null; rebuild' EXIT
   bash "$ORCH" start "$@" || die "could not start orchestrator"
   orc_config
}

# Show the orchestrator settings that decide what these experiments see.
orc_config() {
   python3 - "$LABDIR/orc/orchestrator.conf.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
rows = [
 ("DetectSemiSyncEnforcedQuery", '""', "non-empty result: orchestrator manages semi-sync itself"),
 ("ApplyMySQLPromotionAfterMasterFailover", "true", "orchestrator opens the new primary for writes"),
 ("DelayMasterPromotionIfSQLThreadNotUpToDate", "false", "wait for the chosen replica to apply its relay log"),
 ("RecoveryPeriodBlockSeconds", "3600", "no second recovery of a cluster within this window"),
 ("PreFailoverProcesses", "none", "hooks before promotion; a failure aborts it"),
 ("PostMasterFailoverProcesses", "none", "hooks after promotion; failures are ignored"),
]
import os
print("\nOrchestrator settings (%s):" % os.environ.get("ORC_NAME", "percona/orchestrator 63daf1c3"))
for key, default, meaning in rows:
    value = json.dumps(c[key]) if key in c else default + " (default)"
    value = value.replace(sys.argv[1].rsplit("/orc/", 1)[0], "LAB")
    print("   %s = %s\n       %s" % (key, value, meaning))
PY
}

# Kill the primary and its supervisor, so only orchestrator can restore writes.
kill_primary() {
   local pid safe
   pid=$(cat "$sb"/primary/data/*.pid)
   safe=$(ps -o ppid= -p "$pid" | tr -d ' ')
   ps -o args= -p "$safe" | grep -q mysqld_safe || die "parent of mysqld is not mysqld_safe; not killing it"
   echo "   kill -9 mysqld (pid $pid) and its supervisor mysqld_safe (pid $safe), so it stays down"
   kill -9 "$safe" "$pid"
}

# MariaDB 12 answers OFF where the others answer 0
writable() { case $($1 'SELECT @@global.read_only' 2>/dev/null) in 0|OFF) ;; *) return 1 ;; esac; }
# Sets new (r1 or r2) and other once orchestrator has made a replica writable.
wait_failover() {
   local end=$((SECONDS + 90))
   while [ $SECONDS -lt $end ]; do
      if writable r1; then new=r1 other=r2; return; fi
      if writable r2; then new=r2 other=r1; return; fi
      sleep 1
   done
   die "no failover within 90 seconds; see $LABDIR/orc/orchestrator.log"
}

api() { curl -s --noproxy '*' "http://127.0.0.1:3098/api/$1"; }
port() { $1 'SELECT @@port'; }
gtid() { $1 'SELECT @@global.gtid_executed' | sed 's/\\n//g'; }
errant() {   # what ORCHESTRATOR reports as errant on a node
   api "instance/127.0.0.1/$(port $1)" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("GtidErrant") or "none")'
}
has_errant() { [ "$(errant $1)" != none ]; }
# What orchestrator wrote down about the failover, such as "successful=True promoted_port=8402"
recovery() {
   api audit-recovery | python3 -c '
import json, sys
r = [x for x in json.load(sys.stdin) or [] if x["AnalysisEntry"]["Analysis"].startswith("DeadMaster")]
print("; ".join("successful=%s promoted_port=%s" % (x["IsSuccessful"], (x.get("SuccessorKey") or {}).get("Port")) for x in r) or "none recorded")'
}
