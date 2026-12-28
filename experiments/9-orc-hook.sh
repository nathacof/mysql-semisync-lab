#!/usr/bin/env bash
# Where do failover hooks run, relative to the new primary accepting writes?
# Usage: 9-orc-hook.sh SCENARIO
#   set         PostMasterFailoverProcesses turns semi-sync on
#   set-fail    the same hook fails
#   gated       orchestrator does not open writes; the hook does, after semi-sync
#   gated-fail  the same hook fails
#   preset      leave semi-sync source enabled on a replica beforehand (it stalls)
#   pre-fail    PreFailoverProcesses fails (where a fencing step would report failure)
# DELETES AND REBUILDS the sandbox when it ends.
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/orc-lib.sh"
mode=${1:-}
case $mode in set|set-fail|gated|gated-fail|preset|pre-fail) ;; *) die "usage: $0 set|set-fail|gated|gated-fail|preset|pre-fail" ;; esac
if [ $mode = preset ]; then
   intro "A tempting fix: enable semi-sync source on replicas ahead of time" <<'TXT'
Question: if replicas already had the source side on, would the new primary be safe
          the moment it opens for writes?
Setup:    lossless semi-sync; then rpl_semi_sync_source_enabled=1 on replica r1.
Steps:    commit on the primary and watch whether r1 can still apply it.
          No failover is needed: this fails before one happens.
TXT
   preflight
   trap 'r1 "SET GLOBAL rpl_semi_sync_source_enabled=0"' EXIT
   step "Enable the source side on r1, then commit on the primary"
   act r1 "SET GLOBAL rpl_semi_sync_source_enabled=1"
   act p "INSERT INTO lab.t VALUES (599)"
   sleep 8
   check "HAZARD: r1 cannot apply the transaction" "replication on this node has stopped making progress" "rows with id=599 on r1" "$(rows r1 599)" 0
   check "HAZARD: its applier is waiting for an acknowledgment" "r1 has no replicas, and the timeout means it waits forever" "applier state" \
      "$(r1 "SELECT state FROM information_schema.processlist WHERE user='system user' AND state LIKE '%semi-sync%'")" "Waiting for semi-sync ACK from replica"
   step "Turn it off again"
   act r1 "SET GLOBAL rpl_semi_sync_source_enabled=0"
   wait_until 30 has_row r1 599
   check "r1 applies the row once the setting is off" "confirms the setting was the only cause" "rows with id=599 on r1" "$(rows r1 599)" 1
   finish "Do not leave the semi-sync source side enabled on replicas with these settings." \
      "Their appliers wait for acknowledgments that never come."
fi

hookmode=set
case $mode in gated) hookmode=gated ;; *-fail) hookmode=fail ;; esac

case $mode in
   set)        what="PostMasterFailoverProcesses turns semi-sync on" ;;
   set-fail)   what="the same PostMasterFailoverProcesses hook fails" ;;
   gated)      what="orchestrator does not open writes; the hook does, after enabling semi-sync" ;;
   gated-fail) what="the same gated hook fails" ;;
   pre-fail)   what="a PreFailoverProcesses hook fails (where a fencing step would report failure)" ;;
esac
intro "Failover hooks: $what" <<TXT
Question: can a write be accepted before the hook has made the new primary safe?
Setup:    lossless semi-sync, but DetectSemiSyncEnforcedQuery empty: a hook owns semi-sync.
          The post-failover hook (hooks/post-failover.sh) sleeps 15 seconds to stand in for slow
          calls to other systems.
Steps:    commit a row; kill the primary; catch the first moment a node is writable.
TXT
preflight
extra="\"PostMasterFailoverProcesses\": [\"bash $LABDIR/hooks/post-failover.sh $sb {successorPort} $hookmode\"]"
case $mode in
   gated*)   extra="$extra, \"ApplyMySQLPromotionAfterMasterFailover\": false" ;;
   pre-fail) extra='"PreFailoverProcesses": ["exit 1"]' ;;
esac
export ORC_EXTRA="$extra"

orc_up --no-semi-sync      # the hook owns semi-sync, not orchestrator


step "Commit a row, then kill the primary"
act p "INSERT INTO lab.t VALUES (600)"
kill_primary
start=$SECONDS new=
step "Watch for the first writable node (up to 40 seconds)"
while [ $SECONDS -lt $((start+40)) ] && [ -z "$new" ]; do
   if writable r1; then new=r1 other=r2; elif writable r2; then new=r2 other=r1; fi
   sleep 0.5
done
note "first writable: ${new:-nobody}, after $((SECONDS-start))s"

case $mode in
gated-fail|pre-fail)
   check "No node was opened for writes" "it fails closed: an outage, but no unsafe writes" "writable replica after 40 seconds" "${new:-nobody}" nobody ;;
*)
   [ -n "$new" ] || die "no failover"
   want=0; [ $mode != gated ] || want=1
   if [ $mode = gated ]; then claim="Semi-sync is already on when writes open"; why="there is no unprotected window"
   else claim="HAZARD: semi-sync is still off when writes open"; why="orchestrator opens writes BEFORE running the post hook"; fi
   check "$claim" "$why" "@@rpl_semi_sync_source_enabled on $new" "$($new 'SELECT @@global.rpl_semi_sync_source_enabled')" $want
   sleep 2
   step "Stop the other replica and commit right away"
   act $other "STOP REPLICA IO_THREAD"
   echo "   $new> INSERT INTO lab.t VALUES (601)    (running in the background)"
   $new "INSERT INTO lab.t VALUES (601)" & w=$!
   sleep 4
   if [ $mode = gated ]; then
      check "The commit waits for a replica" "no write can be acknowledged with a single copy" "INSERT still running after 4 seconds" "$(running $w)" yes
   else
      check "HAZARD: the commit succeeded with a single copy" "a client was promised data that no replica has" "INSERT still running after 4 seconds" "$(running $w)" no
   fi
   act $other "START REPLICA IO_THREAD"; wait $w
   sleep 20
   want=1; [ $mode != set-fail ] || want=0
   if [ $mode = set-fail ]; then claim="HAZARD: semi-sync stays off after the failed hook"; why="the cluster remains asynchronous until someone notices"
   else claim="Semi-sync is on once the hook has finished"; why="later commits are protected"; fi
   check "$claim" "$why" "@@rpl_semi_sync_source_enabled on $new" "$($new 'SELECT @@global.rpl_semi_sync_source_enabled')" $want ;;
esac
if [ $mode != pre-fail ]; then
   ok=$(python3 -c 'import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute("select is_successful from topology_recovery").fetchone()[0])' "$LABDIR/orc/orchestrator.sqlite3")
   check "Orchestrator records the recovery as successful" "do not rely on recovery status to detect a failed hook" "topology_recovery.is_successful" "$ok" 1
fi
case $mode in
   set)        finish "A post-failover hook leaves a window where writes are asynchronous." ;;
   set-fail)   finish "A failed post hook leaves an asynchronous primary that looks like a successful recovery." "Monitor semi-sync status directly." ;;
   gated)      finish "Letting the hook open writes closes the window." "The cost is downtime as long as the hook takes." ;;
   gated-fail) finish "With gated promotion a failed hook leaves no primary: safe, but it needs a page." ;;
   pre-fail)   finish "A failing PreFailoverProcesses hook stops promotion, so it is the place for fencing that must succeed." ;;
esac
