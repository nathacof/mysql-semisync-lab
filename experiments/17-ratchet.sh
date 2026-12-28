#!/usr/bin/env bash
# Raise durability one setting at a time on a primary that keeps taking writes,
# then lower it on purpose during an outage.
# DELETES AND REBUILDS the sandbox when it ends.
source "$(dirname "$0")/lib.sh"

intro "The durability ratchet" <<TXT
Question: can a running replicaset move from asynchronous to lossless semi-sync
          without restarting MySQL or failing a write, and can an operator step
          back down during an outage?
Setup:    1 primary, 2 replicas. A writer inserts one row about every 50 milliseconds for
          the whole run. The lab starts with semi-sync switched off.
          An "outage" = STOP REPLICA IO_THREAD on one or both replicas.
          The timeout is 2 s at the first rung (MySQL's default is 10 s).
TXT
preflight
writer= stall=
stop_writers() { touch "$LAB/ratchet.stop"; [ -z "$writer" ] || kill "$writer" 2>/dev/null; }
trap 'stop_writers; rebuild' EXIT

ok="$LAB/ratchet.ok" errs="$LAB/ratchet.err"
: >"$ok"; : >"$errs"; rm -f "$LAB/ratchet.stop"
write_loop() {
   local i=1
   while [ ! -f "$LAB/ratchet.stop" ]; do
      if p "INSERT INTO lab.w VALUES ($i)" 2>>"$errs"; then echo $i >>"$ok"; fi
      i=$((i + 1)); sleep 0.05
   done
}
oks() { wc -l <"$ok" | tr -d ' '; }
advancing() { local a; a=$(oks); sleep 2; [ "$(oks)" -gt "$a" ] && echo yes || echo no; }
cut()  { act $1 "STOP REPLICA IO_THREAD"; }
join() { act $1 "START REPLICA IO_THREAD"; }
source_on() { [ "$(status p Rpl_semi_sync_source_status)" = ON ]; }
# waiting ID: start an insert in the background and report whether it is still running
stalled_insert() {
   echo "   p> INSERT INTO lab.t VALUES ($1)    (running in the background)"
   p "INSERT INTO lab.t VALUES ($1)" 2>>"$errs" & stall=$!
   sleep 3
}

step "Rung 0: asynchronous replication"
act p "SET GLOBAL rpl_semi_sync_source_enabled = 0"
for n in r1 r2; do act $n "SET GLOBAL rpl_semi_sync_replica_enabled = 0; STOP REPLICA IO_THREAD; START REPLICA IO_THREAD"; done
p "CREATE TABLE IF NOT EXISTS lab.w (id INT PRIMARY KEY); DELETE FROM lab.w"
write_loop & writer=$!
cut r1; cut r2
stalled_insert 1
check "A commit does not wait for any replica" "this is the starting risk: OK means one copy" \
   "INSERT still running after 3 seconds" "$(running $stall)" no
check "That row exists only on the primary" "it would be lost with this server" "copies on r1 and r2" "$(rows r1 1)$(rows r2 1)" 00
join r1; join r2

step "Rung 1: semi-sync, switched on under load" "Replica half first, one replica at a time, then the primary's."
for n in r1 r2; do act $n "SET GLOBAL rpl_semi_sync_replica_enabled = 1; STOP REPLICA IO_THREAD; START REPLICA IO_THREAD"; sleep 2; done
act p "SET GLOBAL rpl_semi_sync_source_timeout = 2000"
act p "SET GLOBAL rpl_semi_sync_source_enabled = 1"
wait_until 30 two_replicas
check "Semi-sync is on with both replicas" "no server was restarted" "status, clients" \
   "$(status p Rpl_semi_sync_source_status) $(status p Rpl_semi_sync_source_clients)" "ON 2"
check "The writer is still being answered" "turning it on must not stop writes" "new OKs in 2 seconds" "$(advancing)" yes
cut r1; cut r2
stalled_insert 2
check "With no replica, the commit goes through after the timeout" "protected on a good day, available on a bad one" \
   "INSERT still running after 3 seconds" "$(running $stall)" no
join r1; join r2
wait_until 30 source_on
check "It turns itself back on" "no operator action is needed" "status" "$(status p Rpl_semi_sync_source_status)" ON

step "Rung 2: lossless, never fall back"
act p "SET GLOBAL rpl_semi_sync_source_timeout = 4294967295"
cut r1; cut r2
stalled_insert 3
check "With no replica, the commit waits" "OK now always means a second copy" "INSERT still running after 3 seconds" "$(running $stall)" yes
join r1; wait $stall
check "One returning replica releases it" "the row has two copies when the client hears OK" "copies on primary and r1" "$(rows p 3)$(rows r1 3)" 11
join r2; wait_until 30 two_replicas

step "Rung 3: two acknowledgments"
act p "SET GLOBAL rpl_semi_sync_source_wait_for_replica_count = 2"
cut r2
stalled_insert 4
check "Losing one replica now stops commits" "a third copy is paid for with availability" "INSERT still running after 3 seconds" "$(running $stall)" yes

step "Outage, first choice: step down one rung" "Keep a second copy, give up the third."
act p "SET GLOBAL rpl_semi_sync_source_wait_for_replica_count = 1"
sleep 2
check "The waiting commit is released" "r1 already holds it, so nothing is risked for this row" "INSERT still running 2 seconds later" "$(running $stall)" no
check "Writes continue" "service is back without going async" "new OKs in 2 seconds" "$(advancing)" yes
check "Semi-sync is still on" "every new commit still needs r1" "status" "$(status p Rpl_semi_sync_source_status)" ON

step "Outage, second choice: give up the guarantee" "Now r1 is gone too."
cut r1
stalled_insert 5
check "The commit waits" "lossless is still in force" "INSERT still running after 3 seconds" "$(running $stall)" yes
act p "SET GLOBAL rpl_semi_sync_source_enabled = 0"
sleep 2
check "The waiting commit is released" "the client is told OK" "INSERT still running 2 seconds later" "$(running $stall)" no
check "That row has one copy" "this is the data now at risk (RPO)" "copies on r1 and r2" "$(rows r1 5)$(rows r2 5)" 00
check "Writes continue" "this is the downtime avoided (RTO)" "new OKs in 2 seconds" "$(advancing)" yes

step "Climb back" "Replicas return, then semi-sync goes on again."
join r1; join r2
act p "SET GLOBAL rpl_semi_sync_source_enabled = 1"
act p "SET GLOBAL rpl_semi_sync_source_wait_for_replica_count = 2"
wait_until 30 two_replicas; wait_until 30 source_on
wait_until 30 has_row r1 5; wait_until 30 has_row r2 5
check "The exposed row now has three copies" "the risk ends when the replicas catch up" "copies on r1 and r2" "$(rows r1 5)$(rows r2 5)" 11
check "Lossless with two acknowledgments again" "no restart was needed at any point" "status, clients" \
   "$(status p Rpl_semi_sync_source_status) $(status p Rpl_semi_sync_source_clients)" "ON 2"
check "The writer never got an error" "all of this was done under load" "error lines from any insert" "$(grep -c ERROR "$errs")" 0
touch "$LAB/ratchet.stop"; wait $writer; writer=     # let the last insert finish
note "writer: $(oks) inserts answered OK"
check "Every row the writer was told about is on the primary" "OK must mean something" "rows in lab.w" "$(p 'SELECT COUNT(*) FROM lab.w')" "$(oks)"

finish "Each rung is a dynamic setting, changed on a running primary with no failed write." \
   "Stepping down releases waiting commits with OK: know which copies you are giving up."
