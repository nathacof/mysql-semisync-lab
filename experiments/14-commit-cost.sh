#!/usr/bin/env bash
# The evidence for "Semi-sync 103": what the guarantee costs.
# Usage: 14-commit-cost.sh distance|sync|acks
# DELETES AND REBUILDS the sandbox when it ends.
source "$(dirname "$0")/lib.sh"
mode=${1:-}
case $mode in
   distance) title="What does distance to a replica cost a commit?" ;;
   sync)     title="Does a replica sync its relay log before it acknowledges?" ;;
   acks)     title="What does a second acknowledgment cost?" ;;
   *) die "usage: $0 distance|sync|acks" ;;
esac
intro "$title" <<'TXT'
Setup:    lossless semi-sync (AFTER_SYNC), 1 primary and 2 replicas on one machine.
          Network delay, where used, is simulated by a TCP relay (delay.py).
          Timings depend on your machine, so the checks compare them to each other.
TXT
preflight
relays=()
stop_relays() { [ ${#relays[@]} = 0 ] || kill "${relays[@]}" 2>/dev/null; relays=(); }
trap 'stop_relays; rebuild' EXIT

set_sync() { act r1 "SET GLOBAL sync_relay_log=$1"; act r2 "SET GLOBAL sync_relay_log=$1"; }

case $mode in
distance)
   primary_port=$(p 'SELECT @@port')
   # link NODE PORT: make that replica fetch from the primary through PORT
   link() { $1 "STOP REPLICA; CHANGE REPLICATION SOURCE TO SOURCE_PORT=$2; START REPLICA"; }
   relay() {   # relay PORT ROUND_TRIP_MS
      (exec 3<>/dev/tcp/127.0.0.1/$1) 2>/dev/null && die "something else is listening on 127.0.0.1:$1"
      python3 "$LABDIR/delay.py" "$1" "$primary_port" "$2" & relays+=($!)
      sleep 1
   }
   one_client() {   # prints average milliseconds per commit over 100 single-row commits
      local start=$(date +%s%N)
      yes 'INSERT INTO lab.c (v) VALUES (1);' | head -100 | "$sb/p" -u root || die "insert failed"
      awk -v ns=$(($(date +%s%N) - start)) 'BEGIN { printf "%.1f", ns / 100 / 1e6 }'
   }
   many_clients() {   # prints commits per second for 32 clients, 50 commits each
      local start=$(date +%s%N) i pids=()
      for i in $(seq 32); do
         yes 'INSERT INTO lab.c (v) VALUES (1);' | head -50 | "$sb/p" -u root & pids+=($!)
      done
      for i in "${pids[@]}"; do wait "$i" || die "insert failed"; done
      awk -v ns=$(($(date +%s%N) - start)) 'BEGIN { printf "%.0f", 1600 / (ns / 1e9) }'
   }
   holds() { awk "BEGIN { print ($1) ? \"yes\" : \"no\" }"; }
   # commits sent right after a reconnect stall for about a second in total, so let the links settle first
   attached() { wait_until 60 two_replicas || die "replicas did not reconnect"; sleep 5; }
   p "CREATE TABLE IF NOT EXISTS lab.c (id INT AUTO_INCREMENT PRIMARY KEY, v INT)"
   step "Take relay log syncs out of the picture" "This run isolates the network."
   set_sync 10000
   relay 4400 0; relay 4420 20

   step "Both replicas next door (0 millisecond round trip added)"
   link r1 4400; link r2 4400; attached
   near=$(one_client); note "one client: $near milliseconds per commit"
   step "Both replicas 20 milliseconds away"
   link r1 4420; link r2 4420; attached
   waited() { echo "$(status p Rpl_semi_sync_source_tx_wait_time) $(status p Rpl_semi_sync_source_tx_waits)"; }
   before=$(waited)
   far=$(one_client); note "one client: $far milliseconds per commit"
   avg=$(echo "$before $(waited)" | awk '{ printf "%.0f", ($3 - $1) / ($4 - $2) }')
   note "MySQL's own counters: $avg per acknowledgment wait (Rpl_semi_sync_source_tx_wait_time / tx_waits)"
   many=$(many_clients); note "32 clients: $many commits per second"
   step "One replica next door, the other 20 milliseconds away"
   link r1 4400; link r2 4420; attached
   mixed=$(one_client); note "one client: $mixed milliseconds per commit"

   check "Every commit pays at least the round trip" "the primary cannot answer before the acknowledgment arrives" \
      "$far milliseconds is at least 20 milliseconds" "$(holds "$far >= 20")" yes
   check "Distance is added almost one for one" "no setting removes it" \
      "$far - $near milliseconds is at least 15 milliseconds" "$(holds "$far - $near >= 15")" yes
   check "Clients share the wait" "one acknowledgment covers the commits that arrive together" \
      "$many commits/s is at least 5 times 1000/$far" "$(holds "$many >= 5 * 1000 / $far")" yes
   check "Only the nearest replica sets the latency" "one acknowledgment is enough, so the far replica is not waited for" \
      "$mixed milliseconds is at least 10 milliseconds faster than $far milliseconds" "$(holds "$far - $mixed >= 10")" yes
   check "MySQL reports the wait in microseconds" "read as milliseconds, this number is 1000 times too big" \
      "$avg is between 20000 and 200000 for a 20 millisecond round trip" "$(holds "$avg >= 20000 && $avg < 200000")" yes
   finish "Latency follows the round trip to the nearest replica; many clients share it." ;;
sync)
   # sync operations on r1's relay log; fdatasync is counted here
   ops() { r1 "SELECT COUNT_MISC FROM performance_schema.file_summary_by_event_name WHERE EVENT_NAME='wait/io/file/sql/relaylog'"; }
   applied() { [ "$(r1 "SELECT COUNT(*) FROM lab.t WHERE id BETWEEN $1 AND $1+9")" = 10 ]; }
   ten_commits() {   # ten_commits FIRST_ID: sets delta
      local before i
      sleep 2; before=$(ops)
      for i in $(seq 0 9); do p "INSERT INTO lab.t VALUES ($(($1 + i)))"; done
      wait_until 30 applied "$1" || die "r1 did not apply the rows"
      delta=$(($(ops) - before))
   }
   step "Make r1 the only replica that can acknowledge"
   act r2 "STOP REPLICA IO_THREAD"
   step "The default, sync_relay_log=10000"
   act r1 "SET GLOBAL sync_relay_log=10000"
   ten_commits 100
   check "Ten commits were acknowledged without one relay log sync" "\"received\" means in the replica's memory, not on its disk" \
      "sync operations on r1 over 10 commits" "$delta" 0
   step "sync_relay_log=1"
   act r1 "SET GLOBAL sync_relay_log=1"
   ten_commits 200
   check "Each commit now syncs five times" "it counts events, and a one-row insert is five events" \
      "sync operations on r1 over 10 commits" "$delta" 50
   finish "At the default, an acknowledged transaction can be lost if the replica loses power." \
      "Power loss itself is not tested here." ;;
acks)
   step "One acknowledgment (the default), one replica stopped"
   act r2 "STOP REPLICA IO_THREAD"
   timeout 10 "$sb/p" -u root -e "INSERT INTO lab.t VALUES (20)"
   check "The commit returns" "r1 alone can acknowledge it" "exit code of the INSERT (124 = still waiting after 10 seconds)" $? 0
   step "Require two acknowledgments"
   act p "SET GLOBAL rpl_semi_sync_source_wait_for_replica_count=2"
   echo "   p> INSERT INTO lab.t VALUES (21)    (running in the background)"
   p "INSERT INTO lab.t VALUES (21)" & writer=$!
   wait_until 30 has_row r1 21
   sleep 3
   check "The healthy replica already has the row" "the data is not what the commit is waiting for" "rows with id=21 on r1" "$(rows r1 21)" 1
   check "The commit waits anyway" "two servers must acknowledge, and only one can" "INSERT still running" "$(running $writer)" yes
   act r2 "START REPLICA IO_THREAD"
   wait $writer
   check "The second replica returns and the commit completes" "every OK now means three copies" "exit code of the INSERT" $? 0
   finish "Two acknowledgments with two replicas means either one stopping stops all writes." ;;
esac
