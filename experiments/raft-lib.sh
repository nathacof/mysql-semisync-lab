# Orchestrator in raft mode, 3 nodes unless RAFT_SIZE=2. Source after lib.sh and orc-lib.sh.
# "Host 1" is the primary's host: the primary's mysqld and orchestrator node 1.
# With RAFT_OFFHOST=1 no orchestrator node is on it: host 1 is mysqld alone.
# The replicas reach the primary through a relay (netsim.py) on port 4310, and
# the raft nodes reach each other through it too, so host 1 can be cut off.
RAFT="$LABDIR/raft"
PRIMARY_ADDR=127.0.0.1:4310
ORC="${ORC:-$ORC_REPO/orchestrator}"

rapi()   { curl -s -m 2 --noproxy '*' "http://127.0.0.1:310$1/api/$2"; }
leader() { rapi $1 raft-leader | sed -n 's/.*127\.0\.0\.1:2100\([123]\).*/\1/p'; }
now()    { date +%s.%N; }
secs()   { awk -v a="$1" -v b="$2" 'BEGIN{printf "%.1f", b-a}'; }   # secs FROM TO
alive()  { [ -f "$RAFT/n$1/pid" ] && kill -0 "$(cat "$RAFT/n$1/pid")" 2>/dev/null; }

start_node() {
   (cd "$(dirname "$ORC")" && exec nohup "$ORC" -config "$RAFT/n$1/conf.json" http >>"$RAFT/n$1/log" 2>&1) &
   echo $! >"$RAFT/n$1/pid"; disown $!
}
kill_node() { kill -9 "$(cat "$RAFT/n$1/pid")" 2>/dev/null; rm -f "$RAFT/n$1/pid"; }

raft_down() {
   local f
   for f in "$RAFT"/watchdog.pid "$RAFT"/netsim.pid "$RAFT"/n?/pid; do
      [ -f "$f" ] && kill -9 "$(cat "$f")" 2>/dev/null
   done
   rm -f "$RAFT/isolated" "$RAFT"/watchdog.pid "$RAFT"/netsim.pid "$RAFT"/n?/pid
}

# raft_up [EXTRA_JSON [REPLICA_NET_TIMEOUT]]
raft_up() {
   local extra=${1:-} net=${2:-60} i port size=${RAFT_SIZE:-3} peers
   peers=$(for i in $(seq $size); do printf '"127.0.0.1:2100%s",' $i; done); peers=${peers%,}
   command -v python3 >/dev/null || die "python3 is needed for netsim.py"
   preflight
   trap 'raft_down; rebuild' EXIT
   bash "$LABDIR/orchestrator.sh" build || die "could not build orchestrator"
   bash "$LABDIR/orchestrator.sh" stop >/dev/null
   for port in 3101 3102 3103 4310 20001 20002 20003 21001 21002 21003; do
      (exec 3<>/dev/tcp/127.0.0.1/$port) 2>/dev/null && die "something else is listening on 127.0.0.1:$port"
   done
   rm -rf "$RAFT"; mkdir -p "$RAFT"/n1 "$RAFT"/n2 "$RAFT"/n3
   p "CREATE USER IF NOT EXISTS orc@'127.0.0.1' IDENTIFIED BY 'orc_lab_only'; GRANT ALL ON *.* TO orc@'127.0.0.1'"
   for i in $(seq $size); do
      cat >"$RAFT/n$i/conf.json" <<JSON
{
  "ListenAddress": "127.0.0.1:310$i",
  "BackendDB": "sqlite", "SQLite3DataFile": "$RAFT/n$i/db.sqlite3",
  "RaftEnabled": true, "RaftDataDir": "$RAFT/n$i",
  "RaftBind": "127.0.0.1:2000$i", "RaftAdvertise": "127.0.0.1:2100$i",
  "RaftNodes": [$peers],
  "MySQLTopologyUser": "orc", "MySQLTopologyPassword": "orc_lab_only",
  "HostnameResolveMethod": "none", "MySQLHostnameResolveMethod": "@@report_host",
  "DiscoverByShowSlaveHosts": true, "InstancePollSeconds": 1,
  "RecoverMasterClusterFilters": ["*"],
  "ApplyMySQLPromotionAfterMasterFailover": true, "UseSuperReadOnly": true,
  "DetectSemiSyncEnforcedQuery": "select 1"${extra:+,
  $extra}
}
JSON
      start_node $i
   done
   local node1=dst1 host1=("$RAFT/n1/pid")
   if [ -n "${RAFT_OFFHOST:-}" ]; then node1=dst0 host1=(); fi
   (exec nohup python3 "$LABDIR/netsim.py" "$RAFT" 21001:20001:$node1 21002:20002:dst0 21003:20003:dst0 \
      4310:$(p 'SELECT @@port'):dst1 --host1 "${host1[@]}" "$(ls "$sb"/primary/data/*.pid)" \
      >"$RAFT/netsim.log" 2>&1) &
   echo $! >"$RAFT/netsim.pid"; disown $!
   # replicas reach the primary across the "network"
   for n in r1 r2; do
      $n "STOP REPLICA; SET GLOBAL replica_net_timeout = $net;
          CHANGE REPLICATION SOURCE TO SOURCE_PORT = 4310, SOURCE_CONNECT_RETRY = 1,
          SOURCE_HEARTBEAT_PERIOD = $((net / 2)); START REPLICA"
   done
   wait_until 30 two_replicas || die "replicas did not reconnect through netsim; see $RAFT/netsim.log"
   wait_until 30 has_leader || die "no raft leader; see $RAFT/n1/log"
   rapi "$(leader 1)" "discover/127.0.0.1/4310" >/dev/null
   wait_until 40 all_see_three || die "orchestrator nodes did not discover all 3 MySQL nodes; see $RAFT/n*/log"
   echo
   echo "Orchestrator: $size nodes in raft mode, a majority is 2. $([ -n "${RAFT_OFFHOST:-}" ] && echo "None shares a host with the primary." || echo "Node 1 shares a host with the primary.")"
   echo "   replica_net_timeout on the replicas = ${net} seconds (MySQL's default is 60)"
}
has_leader() { [ -n "$(leader 1)" ]; }
all_see_three() {
   local i
   for i in $(seq ${RAFT_SIZE:-3}); do
      [ "$(rapi $i cluster/$PRIMARY_ADDR | grep -o '"IsLastCheckValid":true' | wc -l)" = 3 ] || return 1
   done
}
# Restart the current leader until it is where the scenario needs it: on|off node 1.
place_leader() {
   local i l
   for i in $(seq 20); do
      l=$(leader 2); [ -n "$l" ] || l=$(leader 3)
      if [ "$1" = on ] && [ "$l" = 1 ]; then break; fi
      if [ "$1" = off ] && [ -n "$l" ] && [ "$l" != 1 ]; then break; fi
      if [ -n "$l" ]; then kill_node $l; sleep 3; start_node $l; fi
      sleep 3
   done
   wait_until 40 all_see_three || die "raft did not settle"
   l=$(leader 2)
   if [ "$1" = on ]; then [ "$l" = 1 ] || die "could not make node 1 the leader"; else [ -n "$l" ] && [ "$l" != 1 ] || die "could not move the leader off node 1"; fi
   note "raft leader is orchestrator node $l"
}
# Wait up to $1 seconds for a writable replica; sets new, or leaves it empty.
wait_new_primary() {
   local end=$((SECONDS + $1))
   new=
   while [ $SECONDS -lt $end ]; do
      if writable r1; then new=r1 other=r2; return 0; fi
      if writable r2; then new=r2 other=r1; return 0; fi
      sleep 0.2
   done
   return 1
}
