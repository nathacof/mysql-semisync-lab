#!/usr/bin/env bash
# Run the experiments behind one or more posts, one after another.
# Usage: run-all.sh [--list] [101|102|103|201|202|203|204|301|302|303|304|304-old|401|402|403|410|bazaar|bazaar-8.0|parsersql|timings]...
# Without a post number it runs 101 to 303. The others have to be named:
#   timings            takes 20 minutes by itself
#   204                experiment 34, about 5 minutes. Downloads MariaDB
#   410                experiment 32, about 5 minutes
#   304, 401 to 403    need private networks and 3 gigabytes of free memory. They delete the sandbox first, to make room
#   304-old            the same, and downloads MySQL 8.0.20
#   bazaar             experiments 27 to 29 and 31, about 45 minutes. Downloads MariaDB and builds a second version of Orchestrator
#   bazaar-8.0         experiment 27 on MySQL 8.0, with the original project's Orchestrator too. Needs MYSQL_SERIES=8.0
#   parsersql          downloads four servers
# DELETES AND REBUILDS the lab sandbox. Do not use the lab while it runs.
# Each step gets its own log, plus one summary log for the run.
# STEP_TIMEOUT=seconds (default 900, times RUNS) stops a step that hangs. RUNS=3 repeats each step of 304 and 401 to 403.
set -uo pipefail
LAB_LOG=none; source "$(dirname "$0")/env.sh"; unset LAB_LOG
LABDIR=$LAB LOGS=$LOG_DIR
STEP_TIMEOUT=${STEP_TIMEOUT:-$((900 * ${RUNS:-1}))}
POSTS="101 102 103 201 202 203 301 302 303"
usage() { echo "usage: $0 [--list] [101|102|103|201|202|203|204|301|302|303|304|304-old|401|402|403|410|bazaar|bazaar-8.0|parsersql|timings]..." >&2; exit 2; }

# post -> "script mode" per line
steps_for() {
   modes() { local s=$1 m; shift; for m in "$@"; do echo "experiments/$s $m"; done; }
   case $1 in
      101) echo "verify.sh" ;;
      102) modes 13-waiting-commit.sh visibility cancel pileup off restart no-replica
           echo "experiments/1-crash-primary.sh" ;;
      103) modes 14-commit-cost.sh distance sync acks
           echo "experiments/2-two-acks.sh"; echo "experiments/4-latency.sh"; echo "experiments/5-relay-sync.sh" ;;
      201) echo "experiments/15-crashed-primary.sh"; modes 15-crashed-primary.sh inject reset
           echo "experiments/3-failover.sh"
           modes 16-evidence-gaps.sh persist returned-write ;;
      202) modes 7-orc-lost-ack.sh lock error
           modes 16-evidence-gaps.sh after-commit fail-if-lagging
           modes 12-orc-apply-guard.sh checks healthy error repair expire restart ;;
      203) echo "experiments/6-orc-failover.sh"; echo "experiments/6-orc-failover.sh --no-semi-sync"
           modes 8-orc-errant.sh level ahead inject reset
           modes 9-orc-hook.sh set set-fail gated gated-fail preset pre-fail
           modes 16-evidence-gaps.sh hook-ampersand
           modes 21-orc-backlog.sh wait nowait limit ;;
      204) local a; for a in healthy slow stopped broken breaks-later; do
              modes "34-mariadb-failover-order.sh receiver-first" $a; modes "34-mariadb-failover-order.sh receiver-last" $a
           done
           modes "34-mariadb-failover-order.sh by-position" stopped broken ;;
      301) modes 10-orc-raft.sh elsewhere colocated no-majority two-nodes-host two-nodes-peer two-servers
           modes 11-orc-raft-fence.sh none none-async default-timeout sql kill kill-late leader-loss agent-crash majority-lost offhost offhost-async ;;
      302) echo "experiments/17-ratchet.sh" ;;
      303) modes 19-write-burst.sh async default braked applier
           modes 20-batch-size.sh onebig batches
           modes 33-latency-anywhere.sh far narrow primary-disk replica-disk hot-row applier wrong-place arrivals way-back burst ;;
      bazaar) modes 7-orc-lost-ack.sh error; modes 16-evidence-gaps.sh fail-if-lagging
           local b c; for b in percona proxysql; do for c in broken slow both-slow; do echo "experiments/27-orc-who-has-the-row.sh $c $b"; done; done
           echo "experiments/27-orc-who-has-the-row.sh both-slow percona delay"
           modes 31-mysql-remembers.sh both-stopped repointed
           for c in 12.3 10.11; do
              for b in both-stopped one-running no-gtid; do echo "experiments/28-mariadb-forgets.sh $b $c"; done
              for b in default wait-120; do echo "experiments/29-orc-mariadb-backlog.sh $b $c"; done
           done ;;
      bazaar-8.0) local b c; for b in openark percona proxysql; do for c in broken slow both-slow; do echo "experiments/27-orc-who-has-the-row.sh $c $b"; done; done ;;
      parsersql) modes 30-parsersql.sh typo mysql-8.4 mysql-9.7 percona-8.0 mariadb-10.11 ;;
      304) local s; for s in group semisync-1 semisync-2; do modes "22-group-or-semisync.sh $s" zone-lost cut-off slow-zone lossy-zone bursts; done
           modes "22-group-or-semisync.sh group" stale; modes "22-group-or-semisync.sh semisync-1" stale ;;
      304-old) modes 23-group-expels-primary.sh old-defaults old-5-seconds current ;;
      401) modes 24-region-latency.sh alone tailers far-replica stretched "stretched 20" five five-one-leader group-and-copy
           modes "26-region-lost.sh gone" tailers group-and-copy five five-one-leader ;;
      402) modes 25-takeover.sh primary-dies primary-and-tailer-die primary-alive not-stopped uninvited-voter ;;
      403) modes "26-region-lost.sh gone" far-replica stretched
           modes "26-region-lost.sh cut-off" tailers far-replica stretched five group-and-copy
           echo "experiments/26-region-lost.sh guess" ;;
      410) modes 32-read-after-write.sh stale wait other-writer cut-off ;;
      timings) echo "experiments/18-orc-timings.sh" ;;
   esac
}

list= groups=()
for a in "$@"; do
   case $a in
      --list) list=1 ;;
      101|102|103|201|202|203|204|301|302|303|304|304-old|401|402|403|410|bazaar|bazaar-8.0|parsersql|timings) groups+=("$a") ;;
      *) usage ;;
   esac
done
[ ${#groups[@]} -gt 0 ] || groups=($POSTS)
case " ${groups[*]} " in *" bazaar-8.0 "*) [ "$MYSQL_SERIES" = 8.0 ] || [ -n "$list" ] || { echo "ERROR: bazaar-8.0 needs MYSQL_SERIES=8.0" >&2; exit 2; } ;; esac
steps=()
for g in "${groups[@]}"; do while read -r s; do steps+=("$s"); done < <(steps_for "$g"); done
if [ -n "$list" ]; then printf '%s\n' "${steps[@]}"; exit 0; fi

for s in "${steps[@]}"; do
   [ -f "$LABDIR/${s%% *}" ] || { echo "ERROR: missing $LABDIR/${s%% *}" >&2; exit 2; }
done
mkdir -p "$LOGS"
exec 9>"$LABDIR/.run-all.lock"
flock -n 9 || { echo "ERROR: another run-all.sh is running" >&2; exit 2; }
unset LAB_LOG
SUMMARY="$LOGS/run-all-$(date -Iseconds).log"
say() { echo "$*" | tee -a "$SUMMARY"; }

# run LOG SCRIPT [MODE]: output goes to the log file only
run() {
   local log=$1; shift
   { echo "# command: $*"; echo "# ran on: $(uname -n), log: $log"; } >"$log"
   # 9>&- : servers left running by a step must not keep the lock
   LAB_LOG="$log" timeout --foreground -k 30 "$STEP_TIMEOUT" bash "$LABDIR/$1" "${@:2}" >>"$log" 2>&1 9>&-
}
fresh_sandbox() {
   local log="$LOGS/dbdeployer-semisync-rebuild-$(date -Iseconds).log"
   run "$log" teardown.sh && run "$log.setup" setup.sh && { rm -f "$log" "$log.setup"; return 0; }
   say "ERROR: could not rebuild the sandbox; see $log and $log.setup"
   return 1
}

# These start their own servers in private networks, and need the memory more than the sandbox does.
own_servers() { case $1 in experiments/2[2-6]-*) return 0 ;; esac; return 1; }
sandbox=            # is it there, and fit for use?
make_room() { local log="$LOGS/dbdeployer-semisync-teardown-$(date -Iseconds).log"; run "$log" teardown.sh && rm -f "$log" || { say "ERROR: could not delete the sandbox; see $log"; return 1; }; }

n=0 bad=0 total=${#steps[@]}
stopped() { say "INTERRUPTED at step $n of $total. Run: bash $LABDIR/teardown.sh"; exit 130; }
trap stopped INT TERM
say "# $total steps on $(uname -n), $(date -Iseconds)"
for s in "${steps[@]}"; do
   n=$((n + 1))
   read -r script mode <<<"$s"
   if own_servers "$script"; then [ "$sandbox" = none ] || { make_room || exit 1; sandbox=none; }
   elif [ "$sandbox" != good ]; then fresh_sandbox || exit 1; sandbox=good; fi
   case $script in *orc*) slug=orchestrator-semisync ;; *) slug=dbdeployer-semisync ;; esac
   sleep 1   # log names have one-second resolution
   log="$LOGS/$slug-$(date -Iseconds).log"
   printf '[%2d/%d] %-44s ' $n $total "$s"
   start=$SECONDS
   run "$log" "$script" $mode; rc=$?
   if [ $rc = 0 ] && grep -q '^EXPERIMENT PASSED' "$log" && ! grep -q '^ *FAIL ' "$log"; then
      result=PASS
   else
      result=FAIL; bad=$((bad + 1)); [ $rc != 124 ] || result="FAIL(timeout)"
   fi
   echo "$result ($((SECONDS - start))s)"
   echo "$result $s $((SECONDS - start))s $log" >>"$SUMMARY"
   # a failed step may leave the sandbox broken; do not let it spoil the next one
   [ "$result" = PASS ] || own_servers "$script" || sandbox=broken
done
say "DONE: $((total - bad)) of $total steps passed, $bad failed. Summary: $SUMMARY"
[ $bad = 0 ]
