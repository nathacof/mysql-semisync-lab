#!/usr/bin/env bash
# The evidence for "Semi-sync 303": the size of a transaction against the semi-sync timeout.
# Usage: 20-batch-size.sh onebig|batches
# BATCH_ROWS=n overrides the batch size, to prove the checks can fail.
# DELETES AND REBUILDS the sandbox when it ends.
source "$(dirname "$0")/lib.sh"
mode=${1:-}
case $mode in
   onebig)  title="Can one large transaction switch semi-sync off by itself?"; BATCH_ROWS=${BATCH_ROWS:-400} ;;
   batches) title="Do the same rows in small batches keep semi-sync on?";      BATCH_ROWS=${BATCH_ROWS:-50} ;;
   *) die "usage: $0 onebig|batches" ;;
esac
ROWS=400 ROW_BYTES=100000 LINK_BYTES=2000000 TIMEOUT=10000
intro "$title" <<TXT
Setup:    1 primary and 2 replicas, lossless (AFTER_SYNC), semi-sync timeout $TIMEOUT milliseconds.
          Each replica reads from the primary through a link capped at $LINK_BYTES bytes per second.
Load:     $ROWS rows of $ROW_BYTES bytes, $BATCH_ROWS rows per transaction, one transaction after another.
          One other client commits a tiny row in a loop, and we time each of those commits.
TXT
preflight
work=$(mktemp -d) relays=() probe_pid=
cleanup() {
   touch "$work/stop"
   [ ${#relays[@]} = 0 ] || kill "${relays[@]}" 2>/dev/null
   p "SET GLOBAL rpl_semi_sync_source_enabled=0"   # release commits that are still waiting
   [ -z "$probe_pid" ] || wait $probe_pid 2>/dev/null
   rm -rf "$work"
   rebuild
}
trap cleanup EXIT

p "DROP TABLE IF EXISTS lab.burst, lab.probe;
   CREATE TABLE lab.burst (id INT PRIMARY KEY, payload LONGBLOB);
   CREATE TABLE lab.probe (id INT AUTO_INCREMENT PRIMARY KEY)"
act p "SET GLOBAL rpl_semi_sync_source_timeout=$TIMEOUT"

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
wait_until 60 dumps && wait_until 30 two_replicas || die "replicas did not reconnect through the capped links"
off_before=$(status p Rpl_semi_sync_source_no_times)
# Semi-sync promises "received", not "applied". Hold the appliers so the two can't be mistaken.
act r1 "STOP REPLICA SQL_THREAD"; act r2 "STOP REPLICA SQL_THREAD"

probe() {   # one tiny commit at a time; writes each wait in milliseconds
   while [ ! -e "$work/stop" ]; do
      local start=$(date +%s%N)
      p "INSERT INTO lab.probe VALUES (NULL)" || return 0
      echo $((($(date +%s%N) - start) / 1000000)) >>"$work/waits"
   done
}
# how many replicas have received every transaction the primary has committed so far
holders() {
   local want n count=0
   want=$(gtids p)
   for n in r1 r2; do
      [ "$($n "SELECT GTID_SUBSET('$want', CONCAT(@@global.gtid_executed, ',', received_transaction_set))
               FROM performance_schema.replication_connection_status")" != 1 ] || count=$((count + 1))
   done
   echo $count
}

step "Load the rows"
: >"$work/waits"
probe & probe_pid=$!
sleep 2
early=
for ((first = 1; first <= ROWS; first += BATCH_ROWS)); do
   last=$((first + BATCH_ROWS - 1)); [ $last -le $ROWS ] || last=$ROWS
   p "SET SESSION cte_max_recursion_depth=$ROWS;
      INSERT INTO lab.burst WITH RECURSIVE n(i) AS (SELECT $first UNION ALL SELECT i+1 FROM n WHERE i<$last)
      SELECT i, REPEAT('x', $ROW_BYTES) FROM n" || die "insert failed"
   [ -n "$early" ] || early=$(holders)   # asked the moment the first batch said OK
done
sleep 2
touch "$work/stop"
off_times=$(($(status p Rpl_semi_sync_source_no_times) - off_before))
longest=$(sort -n "$work/waits" | tail -1)
note "times semi-sync switched off: $off_times"
note "longest wait for a tiny commit: $longest milliseconds"
note "replicas that had received the first transaction when its OK arrived: $early"

case $mode in
   onebig)
      check "One transaction switched semi-sync off" "sending it takes longer than the timeout; no other load is needed" \
         "times semi-sync switched off" "$off_times" 1
      check "Its OK arrived before any replica had received it" "the client was told OK for data only the primary held" \
         "replicas holding it at the OK" "$early" 0
      check "A tiny commit waited behind it" "a one-row insert pays for the large transaction ahead of it" \
         "longest wait is at least 8000 milliseconds" "$([ "$longest" -ge 8000 ] && echo yes || echo no)" yes
      finish "One large transaction is enough to release the brake." ;;
   batches)
      check "Semi-sync never switched off" "each batch is sent well inside the timeout" "times semi-sync switched off" "$off_times" 0
      check "An OK means a replica has received the batch" "the brake held for every transaction" \
         "at least one replica held it at the OK" "$([ "$early" -ge 1 ] && echo yes || echo no)" yes
      check "Tiny commits never waited long" "they queue behind one batch, not the whole load" \
         "longest wait is under 8000 milliseconds" "$([ "$longest" -lt 8000 ] && echo yes || echo no)" yes
      finish "The same rows in batches that fit inside the timeout keep every OK true." ;;
esac
