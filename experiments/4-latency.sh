#!/usr/bin/env bash
# Time single-row commits with semi-sync on and off. Usage: 4-latency.sh [commits]
source "$(dirname "$0")/lib.sh"
n=${1:-1000}
[[ $n =~ ^[1-9][0-9]*$ ]] || die "commits must be a positive number"
intro "What does waiting for a replica cost per commit?" <<'TXT'
Question: how much slower are single-row commits with semi-sync than without?
Setup:    same sandbox, semi-sync switched on and off between runs, 3 alternating runs.
Note:     all nodes share one machine, so network delay is NOT included.
TXT
preflight
trap 'p "SET GLOBAL rpl_semi_sync_source_enabled=1"' EXIT

run() {  # prints average milliseconds per commit
   p "DELETE FROM lab.t"
   local start end
   start=$(date +%s%N)
   seq 1 "$n" | sed 's/.*/INSERT INTO lab.t VALUES (&);/' | "$sb/p" -u root || die "insert failed"
   end=$(date +%s%N)
   awk -v ns=$((end - start)) -v n="$n" 'BEGIN { printf "%.3f", ns / n / 1e6 }'
}

step "$n single-row commits per run" "The columns are average milliseconds per commit; lower is faster."
printf '%-6s %-24s %s\n' run "semi-sync milliseconds" "async milliseconds"
for i in 1 2 3; do
   p "SET GLOBAL rpl_semi_sync_source_enabled=1"; on=$(run)
   p "SET GLOBAL rpl_semi_sync_source_enabled=0"; off=$(run)
   printf '%-6s %-24s %s\n' "$i" "$on" "$off"
done
p "SET GLOBAL rpl_semi_sync_source_enabled=1"
wait_until 30 two_replicas
check "Semi-sync was switched back on" "the experiment must leave the cluster lossless" "Rpl_semi_sync_source_status" "$(status p Rpl_semi_sync_source_status)" ON
finish "Compare the two columns on your own hardware; absolute times depend on storage."
