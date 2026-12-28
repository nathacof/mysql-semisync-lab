#!/usr/bin/env bash
# Orchestrator in raft mode: what does it cost to lose the primary's host when
# that host also holds the raft leader?
# Usage: 10-orc-raft.sh elsewhere|colocated|no-majority|two-nodes-host|two-nodes-peer|two-servers
# DELETES AND REBUILDS the sandbox when it ends.
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/orc-lib.sh"
source "$(dirname "$0")/raft-lib.sh"
mode=${1:-}
case $mode in
   elsewhere)   title="Host dies; the raft leader is on a different host" ;;
   colocated)   title="Host dies; it held both the primary and the raft leader" ;;
   no-majority) title="Host dies while another orchestrator node is already down" ;;
   two-nodes-host) RAFT_SIZE=2 title="Two orchestrator nodes; the primary's host dies" ;;
   two-nodes-peer) RAFT_SIZE=2 title="Two orchestrator nodes; the other node is down when the primary dies" ;;
   two-servers) RAFT_OFFHOST=1 title="A primary with only one replica fails over; what then?" ;;
   *) die "usage: $0 elsewhere|colocated|no-majority|two-nodes-host|two-nodes-peer|two-servers" ;;
esac
if [ "${RAFT_SIZE:-3}" = 2 ]; then
intro "$title" <<TXT
Question: can a raft group of two survive losing one node?
Setup:    lossless semi-sync; 2 orchestrator nodes in raft mode; node 1 runs on
          the primary's host. A majority of 2 is 2.
          two-nodes-host: kill -9 the primary's mysqld and node 1 together.
          two-nodes-peer: kill node 2, then kill only the primary's mysqld.
Limit:    everything runs on one machine, so this is a process crash.
TXT
elif [ "$mode" = two-servers ]; then
intro "$title" <<TXT
Question: with one primary and one replica, can writes continue after a failover?
Setup:    lossless semi-sync; 3 orchestrator nodes in raft mode, none on the
          primary's host. The second replica (r2) is shut down first, leaving a
          two-server cluster.
TXT
else
intro "$title" <<TXT
Question: how long until a new primary is writable, and does failover happen at all?
Setup:    lossless semi-sync; 3 orchestrator nodes in raft mode; orchestrator
          node 1 runs on the primary's host. "Host dies" = kill -9 of the
          primary's mysqld and orchestrator node 1 at the same moment.
Limit:    everything runs on one machine, so this is a process crash, not a
          power cut or a network fault.
TXT
fi
raft_up

if [ "${RAFT_SIZE:-3}" = 2 ]; then
   step "Put the cluster in the starting state"
   check "With both nodes up there is a leader" "otherwise a later 'no failover' would prove nothing" \
      "a leader is known to node 1" "$(has_leader && echo yes || echo no)" yes
   act p "INSERT INTO lab.t VALUES (1000)"
   if [ $mode = two-nodes-peer ]; then
      step "The other orchestrator node dies" "The primary and node 1 stay up."
      note "kill -9 orchestrator node 2"; kill_node 2; sleep 5
      step "Then the primary's mysqld dies"
      kill_primary; survivor=1
   else
      step "Host 1 dies"
      kill_primary; note "kill -9 orchestrator node 1"; kill_node 1; survivor=2
   fi
   step "Wait 45 seconds" "One orchestrator node of two is left."
   wait_new_primary 45
   check "No replica was promoted" "one of two is not a majority, so the survivor must not act" \
      "writable replica after 45 seconds" "${new:-none}" none
   check "The survivor knows of no leader" "without a majority nobody may decide" \
      "leader seen by node $survivor" "$(leader $survivor | grep . || echo none)" none
   finish "A raft group of two cannot lose either node: it then stops all failover."
fi

if [ $mode = two-servers ]; then
   step "Make it a two-server cluster"
   note "shut down r2"; "$sb/node2/stop" >/dev/null; sleep 10
   act p "INSERT INTO lab.t VALUES (1000)"
   step "The primary's mysqld dies"
   kill_primary
   wait_new_primary 90 || die "no failover within 90 seconds; see $RAFT/n*/log"
   check "The only replica was promoted" "the first failure is survivable" "writable server" "$new" r1
   check "The acknowledged row survived" "the client was told it committed" "rows with id=1000 on r1" "$(rows r1 1000)" 1
   step "Write to the new primary"
   echo "   r1> INSERT INTO lab.t VALUES (1001)    (running in the background)"
   r1 "INSERT INTO lab.t VALUES (1001)" 2>"$LAB/insert.err" & writer=$!
   sleep 15
   check "The write is still waiting" "there is no replica left to acknowledge it" \
      "INSERT still running after 15 seconds" "$(running $writer)" yes
   finish "Two servers survive one failure, then writes wait until a new replica exists."
fi

step "Put the cluster in the starting state"
if [ $mode = elsewhere ]; then place_leader off; else place_leader on; fi
if [ $mode = no-majority ]; then
   note "kill orchestrator node 2: nodes 1 and 3 are still a majority"
   kill_node 2; sleep 5
   check "Orchestrator still has a leader with one node down" "2 of 3 is a majority" "leader seen by node 3" "$(leader 3)" 1
fi
act p "INSERT INTO lab.t VALUES (1000)"

step "Host 1 dies"
start=$(now)
kill_primary
note "kill -9 orchestrator node 1"
kill_node 1

if [ $mode = no-majority ]; then
   step "Wait 45 seconds" "Only node 3 is left. One of three is not a majority."
   wait_new_primary 45
   check "No replica was promoted" "a lone orchestrator node must not act; the cost is that writes stay down" \
      "writable replica after 45 seconds" "${new:-none}" none
   check "The survivor knows of no leader" "without a majority nobody may decide" "leader seen by node 3" "$(leader 3 | grep . || echo none)" none
   finish "Losing two of three orchestrator nodes stops all failover." \
      "Placing one of them on the primary's host makes a single host failure one of those two."
fi

wait_new_primary 90 || die "no failover within 90 seconds; see $RAFT/n*/log"
took=$(secs $start $(now))
step "Examine the result"
note "TIMING: $new was writable ${took} seconds after host 1 died (mode: $mode)"
l=$(leader 2)
check "A surviving node is the raft leader" "the dead node cannot lead a recovery" "leader is node 2 or 3" "$([ "$l" = 2 ] || [ "$l" = 3 ] && echo yes || echo no)" yes
check "The acknowledged row survived" "the client was told it committed" "rows with id=1000 on $new" "$(rows $new 1000)" 1
finish "A new primary was writable ${took} seconds after the host died." \
   "Compare the elsewhere and colocated runs over several trials; one run is noisy."
