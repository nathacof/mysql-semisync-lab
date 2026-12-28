#!/usr/bin/env bash
# Errant GTIDs: what orchestrator detects, promotes and "repairs".
# Usage: 8-orc-errant.sh level|ahead|inject|reset
# DELETES AND REBUILDS the sandbox when it ends.
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/orc-lib.sh"
mode=${1:-}
case $mode in
   level)  title="Errant write on a replica that is level with the others"
           story="r1 gets a local write; both replicas are equally up to date; the primary dies." ;;
   ahead)  title="Errant write on the replica that is also the most advanced"
           story="r1 gets a local write; r2 falls behind; the primary dies." ;;
   inject) title="Old primary returns; repair with gtid-errant-inject-empty"
           story="a commit no replica has; failover; restart the old primary; attach it; repair." ;;
   reset)  title="Old primary returns; repair with gtid-errant-reset-master"
           story="a commit no replica has; failover; restart the old primary; attach it; repair." ;;
   *) die "usage: $0 level|ahead|inject|reset" ;;
esac
intro "$title" <<TXT
Background: an errant GTID is a transaction a node has that its primary does not.
Setup:      lossless semi-sync; orchestrator manages semi-sync and failover.
Steps:      $story
TXT
orc_up

errant_write() {
   sleep 4
   check "Before the test, orchestrator reports r1 clean" "control: so a later flag is caused by our write" "errant GTIDs on r1 per orchestrator" "$(errant r1)" none
   act r1 "SET GLOBAL super_read_only=0; INSERT INTO lab.t VALUES (9000); SET GLOBAL super_read_only=1"
   wait_until 30 has_errant r1
   check "Orchestrator flags r1 as errant" "detection works for a node that is replicating" "r1 flagged" "$(has_errant r1 && echo yes || echo no)" yes
   note "Errant set reported: $(errant r1)"
}

case $mode in
level)
   step "Errant write on r1"; errant_write
   step "Primary dies"; kill_primary; wait_failover; sleep 12
   check "The clean replica r2 is promoted" "orchestrator breaks a tie against the errant replica" "promoted replica" "$new" r2
   check "The errant row did not reach the new primary" "the stray write stays contained" "rows with id=9000 on r2" "$(rows r2 9000)" 0
   check "r1 is still flagged, now under r2" "the problem remains visible for an operator" "r1 flagged" "$(has_errant r1 && echo yes || echo no)" yes
   finish "When replicas are level, orchestrator avoids the errant one." ;;
ahead)
   step "Errant write on r1"; errant_write
   step "r2 falls behind"
   act r2 "STOP REPLICA IO_THREAD"
   act p "INSERT INTO lab.t VALUES (9002)"; sleep 4
   step "Primary dies"; kill_primary; wait_failover; sleep 12
   check "HAZARD: the errant replica r1 is promoted" "being most advanced outranks being clean" "promoted replica" "$new" r1
   check "HAZARD: the errant row has spread to r2" "a stray write is now part of the cluster's data" "rows with id=9000 on r2" "$(rows r2 9000)" 1
   check "HAZARD: r1 is no longer reported errant" "errant is relative to the primary, and r1 now is the primary" "errant GTIDs on r1" "$(errant r1)" none
   check "Nor is r2" "no alert remains to tell anyone this happened" "errant GTIDs on r2" "$(errant r2)" none
   finish "An errant replica that is ahead gets promoted, and the evidence disappears." \
      "Alert on errant GTIDs and fix them BEFORE a failover." ;;
inject|reset)
   step "Primary dies holding a commit that no replica has"
   act r1 "STOP REPLICA IO_THREAD"; act r2 "STOP REPLICA IO_THREAD"
   echo "   p> INSERT INTO lab.t VALUES (9001)    (running in the background; it blocks)"
   p "INSERT INTO lab.t VALUES (9001)" 2>/dev/null & w=$!
   sleep 3; kill_primary; wait $w || true
   wait_failover; sleep 8
   note "orchestrator promoted $new"

   step "The old primary comes back"
   "$sb/primary/start" >/dev/null; sleep 12
   diff=$($new "SELECT GTID_SUBTRACT('$(gtid p)', @@global.gtid_executed)")
   note "Old primary minus new primary: $diff"
   check "It really has an extra transaction" "compared directly with SQL, not through orchestrator" "extra GTIDs exist" "$([ -n "$diff" ] && echo yes || echo no)" yes
   check "HAZARD: orchestrator does not report it" "it only checks nodes that are replicating" "errant GTIDs on old primary per orchestrator" "$(errant p)" none
   old=$(port p) np=$(port $new)
   check "Orchestrator refuses to re-attach it" "an operator has to do this by hand" "relocate API response" \
      "$(api relocate/127.0.0.1/$old/127.0.0.1/$np | grep -o '"Code":"[A-Z]*"' | head -1)" '"Code":"ERROR"'

   step "Read the extra transaction out of its binary log" "Do this BEFORE any repair: it may be the only copy."
   basedir=$(p 'SELECT @@basedir')
   echo "   mysqlbinlog --include-gtids='$diff' -vv primary/data/mysql-bin.*"
   events=$("${basedir%/}/bin/mysqlbinlog" --include-gtids="$diff" -vv "$sb"/primary/data/mysql-bin.[0-9]* | grep '^###')
   sed 's/^/      /' <<<"$events"
   check "The missing row can be recovered from the binlog" "this is how to salvage it" "row value 9001 present" "$(grep -q '@1=9001' <<<"$events" && echo yes || echo no)" yes

   step "Attach the old primary by hand"
   act p "SET GLOBAL super_read_only=1; CHANGE REPLICATION SOURCE TO SOURCE_HOST='127.0.0.1', SOURCE_PORT=$np, SOURCE_USER='rsandbox', SOURCE_PASSWORD='rsandbox', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1; START REPLICA"
   wait_until 30 has_errant p
   check "Now orchestrator flags it" "once it replicates, the comparison happens" "old primary flagged" "$(has_errant p && echo yes || echo no)" yes

   api=inject-empty; [ $mode = inject ] || api=reset-master
   step "Repair with gtid-errant-$api"
   check "The API reports success" "an operator would consider the node fixed" "API response" \
      "$(api gtid-errant-$api/127.0.0.1/$old | grep -o '"Code":"[A-Z]*"' | head -1)" '"Code":"OK"'
   sleep 8
   check "Orchestrator reports the node clean" "the alert goes away" "errant GTIDs on old primary" "$(errant p)" none
   check "HAZARD: the old primary still has the extra row" "only GTID bookkeeping changed, not data" "rows with id=9001 on old primary" "$(rows p 9001)" 1
   check "HAZARD: the new primary does not have it" "the two now differ and nothing reports it" "rows with id=9001 on $new" "$(rows $new 9001)" 0
   finish "Both repair APIs clear the errant GTID and leave the data different." \
      "Save the transaction if needed, then rebuild the node from the new primary." ;;
esac
