#!/usr/bin/env bash
# What does sync_relay_log=1 cost? Usage: 5-relay-sync.sh [commits] [rounds]
# Saves its report under results/.
source "$(dirname "$0")/lib.sh"
n=${1:-1000}; rounds=${2:-5}
[[ $n =~ ^[1-9][0-9]*$ && $rounds =~ ^[1-9][0-9]*$ ]] || die "usage: $0 [commits] [rounds]"
intro "What does sync_relay_log=1 cost?" <<'TXT'
Question: replicas acknowledge after writing the relay log. What does syncing it to disk cost?
Setup:    four combinations of semi-sync on/off and sync_relay_log 1 or 10000,
          repeated over several rounds with the order alternated.
Columns:  ms_per_commit = average time per single-row commit;
          r1_relaylog_ops_per_commit = relay log syncs and similar file operations on r1.
TXT
preflight

set_sync() { r1 "SET GLOBAL sync_relay_log=$1"; r2 "SET GLOBAL sync_relay_log=$1"; }
set_semi() { p "SET GLOBAL rpl_semi_sync_source_enabled=$1"; [ "$1" = 0 ] || wait_until 30 two_replicas || die "replicas did not return"; }
trap 'set_sync 1; p "SET GLOBAL rpl_semi_sync_source_enabled=1"' EXIT

# file operations other than read/write on r1's relay log; fdatasync is counted here
misc_ops() { r1 "SELECT COUNT_MISC FROM performance_schema.file_summary_by_event_name WHERE EVENT_NAME='wait/io/file/sql/relaylog'"; }
synced_up() { [ "$(r1 "SELECT COUNT(*) FROM lab.t")" = "$n" ] && [ "$(r2 "SELECT COUNT(*) FROM lab.t")" = "$n" ]; }

measure() {  # $1 = semi-sync 0|1, $2 = sync_relay_log; prints "milliseconds ops_per_commit"
   set_semi 1; p "DELETE FROM lab.t"; wait_until 120 r1_empty || die "r1 is lagging"
   set_sync "$2"; set_semi "$1"
   local before start end
   before=$(misc_ops); start=$(date +%s%N)
   seq 1 "$n" | sed 's/.*/INSERT INTO lab.t VALUES (&);/' | "$sb/p" -u root || die "insert failed"
   end=$(date +%s%N)
   wait_until 120 synced_up || die "replicas did not catch up"
   awk -v ns=$((end - start)) -v n="$n" -v ops=$(($(misc_ops) - before)) \
      'BEGIN { printf "%.3f %.2f", ns / n / 1e6, ops / n }'
}
r1_empty() { [ "$(r1 "SELECT COUNT(*) FROM lab.t")" = 0 ] && [ "$(r2 "SELECT COUNT(*) FROM lab.t")" = 0 ]; }
median() { sort -n | awk '{a[NR]=$1} END {print (NR%2) ? a[(NR+1)/2] : (a[NR/2]+a[NR/2+1])/2}'; }

mkdir -p "$LAB/results"
out="$LAB/results/relay-sync-$(date +%Y%m%d-%H%M%S).txt"
raw=$(mktemp)
{
   echo "MySQL $(p 'SELECT VERSION()'), $n commits, $rounds rounds, $(date)"
   echo
   echo "round semi_sync sync_relay_log ms_per_commit r1_relaylog_ops_per_commit"
   for i in $(seq 1 "$rounds"); do
      # alternate the order so slow drift does not favor one setting
      configs=("1 1" "1 10000" "0 1" "0 10000")
      [ $((i % 2)) = 0 ] && configs=("0 10000" "0 1" "1 10000" "1 1")
      for c in "${configs[@]}"; do
         res=$(measure $c) || exit 1
         echo "$i $c $res" | tee -a "$raw"
      done
   done
   echo
   echo "Median milliseconds per commit:"
   for c in "1 1" "1 10000" "0 1" "0 10000"; do
      set -- $c
      m=$(awk -v s="$1" -v r="$2" '$2==s && $3==r {print $4}' "$raw" | median)
      o=$(awk -v s="$1" -v r="$2" '$2==s && $3==r {print $5}' "$raw" | median)
      echo "semi_sync=$1 sync_relay_log=$2  $m milliseconds  ($o relay log ops per commit)"
   done
} | tee "$out"
status=${PIPESTATUS[0]}
rm -f "$raw"
[ "$status" = 0 ] || die "experiment did not finish"
set_semi 1
check "Semi-sync was switched back on" "the experiment must leave the cluster lossless" "Rpl_semi_sync_source_status" "$(status p Rpl_semi_sync_source_status)" ON
check "sync_relay_log was restored on r1" "later experiments expect it to be 1" "@@sync_relay_log on r1" "$(set_sync 1; r1 'SELECT @@sync_relay_log')" 1
echo "Report: $out"
finish "With semi-sync the client waits for the replica's relay log sync." \
   "Relaxing it is faster, but an acknowledged transaction may then be only in the replica's memory."
