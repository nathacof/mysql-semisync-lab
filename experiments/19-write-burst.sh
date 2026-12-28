#!/usr/bin/env bash
# The evidence for "Semi-sync 303": what the brake does under a write burst.
# Usage: 19-write-burst.sh async|default|braked|applier
# SOURCE_TIMEOUT=milliseconds overrides the semi-sync timeout, to prove the checks can fail.
# CLIENT_ROWS=n limits each client in the burst, to prove that a limit is caught.
# DELETES AND REBUILDS the sandbox when it ends.
source "$(dirname "$0")/lib.sh"
mode=${1:-}
case $mode in
   async)   title="Without a brake: what does a write burst leave behind?";   timeout=${SOURCE_TIMEOUT:-10000} ;;
   default) title="Does the brake hold at MySQL's default timeout?";          timeout=${SOURCE_TIMEOUT:-10000} ;;
   braked)  title="What does a brake that never releases do under a burst?";  timeout=${SOURCE_TIMEOUT:-4294967295} ;;
   applier) title="Does the brake react to a replica that can't apply?";      timeout=${SOURCE_TIMEOUT:-4294967295} ;;
   *) die "usage: $0 async|default|braked|applier" ;;
esac
CLIENTS=16 ROW_BYTES=100000 LINK_BYTES=2000000 BACKFILL_ROWS=400 RUN_SECONDS=30
# No practical limit: clients write until the cut. Ids are client * 100000 + i, so stay below 100000.
CLIENT_ROWS=${CLIENT_ROWS:-99999}
[ "$CLIENT_ROWS" -lt 100000 ] || die "CLIENT_ROWS must be below 100000, or ids collide"
intro "$title" <<TXT
Setup:    1 primary and 2 replicas on one machine, semi-sync timeout $timeout milliseconds
          ($([ $mode = async ] && echo "semi-sync switched OFF for this run" || echo "lossless, AFTER_SYNC")).
Load:     $CLIENTS clients insert rows of $ROW_BYTES bytes. After 4 seconds a "backfill" adds
          $BACKFILL_ROWS rows in ONE transaction (40 megabytes).
          Each replica reads from the primary through a link capped at $LINK_BYTES bytes per second.
          (The applier run uses no cap and no backfill; it stops the appliers instead.)
TXT
preflight
work=$(mktemp -d) relays=() clients=() backfill_pid=
cleanup() {
   touch "$work/stop"
   [ ${#relays[@]} = 0 ] || kill "${relays[@]}" 2>/dev/null
   p "SET GLOBAL rpl_semi_sync_source_enabled=0"   # release commits that are still waiting
   # by name: a bare wait would also wait for the log's tee, and never return
   for pid in "${clients[@]}" $backfill_pid; do wait $pid 2>/dev/null; done
   rm -rf "$work"
   rebuild
}
trap cleanup EXIT

p "DROP TABLE IF EXISTS lab.burst; CREATE TABLE lab.burst (id INT PRIMARY KEY, payload LONGBLOB)"
act p "SET GLOBAL rpl_semi_sync_source_timeout=$timeout"
[ $mode != async ] || act p "SET GLOBAL rpl_semi_sync_source_enabled=0"

# insert ID: one commit. The id is recorded only after the primary answers OK.
insert() { p "INSERT INTO lab.burst VALUES ($1, REPEAT('x', $ROW_BYTES))" 2>>"$work/errors" && echo "$1" >>"$work/answered"; }
client() {   # client NUMBER COMMITS
   local i
   for i in $(seq "$2"); do
      [ ! -e "$work/stop" ] || return 0
      insert $(($1 * 100000 + i)) || return 0
   done
}
holds() { [ "$1" -gt 0 ] && echo yes || echo no; }
: >"$work/answered"

if [ $mode = applier ]; then
   step "Stop both appliers (the stand-in for replicas that apply too slowly)"
   act r1 "STOP REPLICA SQL_THREAD"; act r2 "STOP REPLICA SQL_THREAD"
   step "Send 320 commits from $CLIENTS clients"
   for c in $(seq $CLIENTS); do client $c 20 & clients+=($!); done
   wait "${clients[@]}"
   answered=$(wc -l <"$work/answered")
   visible=$(r1 "SELECT COUNT(*) FROM lab.burst")
   note "answered OK: $answered, visible on r1: $visible"
   check "Every commit succeeds" "receipt is all the primary waits for" "commits answered OK" "$answered" 320
   check "The replica shows none of them" "the backlog grows and the client can't tell" "rows visible on r1" "$visible" 0
   check "Semi-sync reports all is well" "its status says nothing about the applier" \
      "Rpl_semi_sync_source_status" "$(status p Rpl_semi_sync_source_status)" ON
   act r1 "START REPLICA SQL_THREAD"
   wait_until 60 eval '[ "$(r1 "SELECT COUNT(*) FROM lab.burst")" = 320 ]' || true
   check "The rows were on the replica all along" "received, waiting in the relay log" \
      "rows on r1 after its applier restarts" "$(r1 "SELECT COUNT(*) FROM lab.burst")" 320
   finish "Semi-sync brakes on receipt. It does not brake for a slow applier."
fi

step "Put a capped link in front of each replica"
primary_port=$(p 'SELECT @@port')
port=4440
for n in r1 r2; do
   (exec 3<>/dev/tcp/127.0.0.1/$port) 2>/dev/null && die "something else is listening on 127.0.0.1:$port"
   python3 "$LABDIR/delay.py" $port "$primary_port" 0 $LINK_BYTES & relays+=($!)
   sleep 1
   $n "STOP REPLICA; CHANGE REPLICATION SOURCE TO SOURCE_PORT=$port; START REPLICA"
   port=$((port + 1))
done
dumps() { [ "$(p "SELECT COUNT(*) FROM information_schema.processlist WHERE command LIKE 'Binlog Dump%'")" = 2 ]; }
wait_until 60 dumps ||
   die "replicas did not reconnect through the capped links"
[ $mode = async ] || wait_until 30 two_replicas || die "semi-sync replicas did not reconnect"
off_before=$(status p Rpl_semi_sync_source_no_times)

step "Run the burst for $RUN_SECONDS seconds"
for c in $(seq $CLIENTS); do client $c $CLIENT_ROWS & clients+=($!); done
sleep 4
note "backfill starts"
p "SET SESSION cte_max_recursion_depth=$BACKFILL_ROWS;
   INSERT INTO lab.burst WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<$BACKFILL_ROWS)
   SELECT 9000000+i, REPEAT('x', $ROW_BYTES) FROM n" 2>>"$work/errors" && : >"$work/backfill-answered" & backfill_pid=$!
sleep $((RUN_SECONDS - 4))

step "Freeze the list of answered commits, then cut both links (the primary is lost)"
cp "$work/answered" "$work/frozen"
writing=0
for pid in "${clients[@]}"; do [ "$(running $pid)" = no ] || writing=$((writing + 1)); done
backfill=no; [ ! -e "$work/backfill-answered" ] || backfill=yes
semisync=$(status p Rpl_semi_sync_source_status)
off_times=$(($(status p Rpl_semi_sync_source_no_times) - off_before))
kill "${relays[@]}"; relays=()
touch "$work/stop"

step "Let each replica apply everything it received"
for n in r1 r2; do
   $n "STOP REPLICA IO_THREAD"
   got=$($n "SELECT received_transaction_set FROM performance_schema.replication_connection_status" | sed 's/\\n//g')
   [ "$($n "SELECT WAIT_FOR_EXECUTED_GTID_SET('$got', 120)")" = 0 ] || die "$n did not finish applying"
   $n "SELECT id FROM lab.burst" >"$work/$n"
done
sort -u "$work/r1" "$work/r2" >"$work/held"
cp "$work/frozen" "$work/acked"
[ $backfill = no ] || seq 9000001 $((9000000 + BACKFILL_ROWS)) >>"$work/acked"
answered=$(wc -l <"$work/acked")
missing=$(sort "$work/acked" | comm -23 - "$work/held" | wc -l)
note "rows answered OK: $answered (backfill answered: $backfill)"
note "answered rows on NEITHER replica: $missing"
note "semi-sync at the cut: $semisync, times it switched off during the burst: $off_times"

check "The primary was answering clients" "a run with no answered commit proves nothing" \
   "at least one commit answered OK" "$(holds $answered)" yes
check "Every client was still writing at the cut" "otherwise the size of the load decides the counts, not the brake" \
   "clients still running at the cut" "$writing" $CLIENTS
case $mode in
   async)
      check "Answered rows exist only on the lost primary" "nothing slowed the writers to the speed of the link" \
         "rows missing from both replicas is above 0" "$(holds $missing)" yes
      finish "Without a brake, the burst becomes data only the primary holds." ;;
   default)
      check "The backfill switched semi-sync off" "one transaction took longer to send than the timeout" \
         "times semi-sync switched off is above 0" "$(holds $off_times)" yes
      check "Answered rows exist only on the lost primary" "the brake released in the middle of the burst" \
         "rows missing from both replicas is above 0" "$(holds $missing)" yes
      finish "At the default timeout the brake releases during the burst it should hold." ;;
   braked)
      check "Semi-sync never switched off" "the wait has no practical limit" "times semi-sync switched off" "$off_times" 0
      check "Semi-sync is still on at the cut" "the backfill waited its turn" "Rpl_semi_sync_source_status" "$semisync" ON
      check "The backfill finished" "a brake slows work down; it does not stop it" "backfill answered OK" "$backfill" yes
      check "No answered row is missing" "every OK means a replica already had the data" \
         "rows missing from both replicas" "$missing" 0
      finish "The burst made commits slow. It did not make any OK a lie." ;;
esac
