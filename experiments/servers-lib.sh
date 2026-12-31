# MySQL servers in private networks: source, replicas, groups and log tailers, the load, and the lost-write count.
# Source it after net-lib.sh; do not run it.
#
#   get_ready                  downloads MySQL if it isn't there, and builds the log tailer if TAILER=1. No server is started
#   start_servers N...         plain servers with GTIDs, and an account for replication. EXTRA_CNF adds settings to all of them,
#                              and extra_cnf N, if you define it, to one
#   follow N SOURCE            N replicates from SOURCE
#   start_group N...           a Group Replication group. The first one is the primary
#   start_tailer N SOURCE      a log tailer on machine N
#   start_load                 CLIENTS clients on server 1, each inserting one tiny row, then pausing PAUSE seconds
#   kill_machine N...          the network goes first, so whatever was on its way is lost. Then kill -9
TAILER=${TAILER:-} CLIENTS=${CLIENTS:-8} PAUSE=${PAUSE:-0.02}
NEVER=4294967295          # the longest semi-sync timeout MySQL allows, about 50 days
# binlogsrv only knows semi-sync by its old names, so with a tailer the servers load the old plugins
if [ -n "$TAILER" ]; then S=master R=slave; else S=source R=replica; fi

get_ready() {
   local v=${MYSQL_VERSION:-}
   if [ -z "$v" ]; then
      v=$(ls "$BINARIES" 2>/dev/null | grep '^8\.4\.' | sort -V | tail -1)
      [ -n "$v" ] || { step "Download MySQL"; bash "$LABDIR/setup.sh" --fetch || die "could not get MySQL"; v=$(ls "$BINARIES" | grep '^8\.4\.' | sort -V | tail -1); }
   fi
   [ -x "$BINARIES/$v/bin/mysqld" ] || die "no MySQL $v in $BINARIES"
   export MYSQL_BASE="$BINARIES/$v"
   mkdir -p "$LAB/build"
   if [ -n "$TAILER" ] && [ ! -x "$LAB/build/binlogsrv/binlogsrv-patched" ]; then
      step "Build the log tailer (binlogsrv with the lab's patches)"
      bash "$LABDIR/binlogsrv/build.sh" || die "could not build binlogsrv"
   fi
}

[ -z "${INSIDE:-}" ] || { B=$MYSQL_BASE; export LD_LIBRARY_PATH=$B/lib; }
D=$WORK
q() { local n=$1; shift; "$B/bin/mysql" --no-defaults -uroot -S /run/n$n.sock "$@"; }
ask() { q $1 -BNre "$2"; }                                                # ask N SQL: only the value
quick() { local n=$1; shift; timeout "$1" "$B/bin/mysql" --no-defaults -uroot -S /run/n$n.sock -BNre "$2" 2>/dev/null; }   # quick N SECONDS SQL
tell() { printf '   server %s> %s\n' "$1" "$2"; q $1 -e "$2"; }           # show the statement, then run it
gstatus() { ask $1 "SELECT variable_value FROM performance_schema.global_status WHERE variable_name='$2'"; }

run_mysqld() {
   on $1 "$B/bin/mysqld" --defaults-file="$D/n$1.cnf" >/dev/null 2>&1 & disown
   local t; for t in $(seq 100); do q $1 -e 'SELECT 1' >/dev/null 2>&1 && return 0; sleep 0.3; done; return 1
}
start_servers() {
   local i pids=() reset="RESET BINARY LOGS AND GTIDS" auth="BY 'repl'"
   SERVERS="$*"
   [ -z "$TAILER" ] || auth="WITH mysql_native_password BY 'repl'"
   [ -z "${OLD_MYSQL:-}" ] || reset="RESET MASTER"
   for i in $SERVERS; do
      cat >"$D/n$i.cnf" <<C
[mysqld]
user=root
basedir=$B
plugin-dir=$B/lib/plugin
datadir=$D/n$i
socket=/run/n$i.sock
log-error=$D/n$i.err
pid-file=/run/n$i.pid
port=3306
mysqlx=OFF
server-id=$i
report-host=10.9.0.$i
log-bin=binlog
gtid-mode=ON
enforce-gtid-consistency=ON
innodb-buffer-pool-size=64M
max-connections=500
$([ -z "$TAILER" ] || echo loose-mysql-native-password=ON)
${EXTRA_CNF:-}
$(declare -F extra_cnf >/dev/null && extra_cnf $i)
C
      "$B/bin/mysqld" --defaults-file="$D/n$i.cnf" --initialize-insecure 2>/dev/null & pids[$i]=$!
   done
   for i in $SERVERS; do wait ${pids[$i]} || { tail -5 "$D/n$i.err"; die "server $i did not initialize"; }; done
   for i in $SERVERS; do run_mysqld $i || { tail -5 "$D/n$i.err"; die "server $i did not start"; }; done
   for i in $SERVERS; do
      q $i -e "SET sql_log_bin=0; CREATE USER repl@'%' IDENTIFIED $auth;
               GRANT REPLICATION SLAVE, REPLICATION CLIENT, CONNECTION_ADMIN, BACKUP_ADMIN ON *.* TO repl@'%'; $reset" || die "server $i: setup failed"
      [ -n "${OLD_MYSQL:-}" ] || q $i -e "SET sql_log_bin=0; GRANT GROUP_REPLICATION_STREAM ON *.* TO repl@'%'; $reset" 2>/dev/null
      [ -n "${OLD_MYSQL:-}" ] || q $i -e "$reset"
   done
}
semisync_cnf() { printf '%s\n' plugin-load-add=semisync_$S.so plugin-load-add=semisync_$R.so loose-rpl_semi_sync_${S}_timeout=$NEVER; }
follow() {
   q $1 -e "SET GLOBAL super_read_only=ON; CHANGE REPLICATION SOURCE TO SOURCE_HOST='10.9.0.$2', SOURCE_USER='repl', SOURCE_PASSWORD='repl',
            SOURCE_AUTO_POSITION=1, SOURCE_CONNECT_RETRY=1$([ -n "$TAILER" ] || echo ", GET_SOURCE_PUBLIC_KEY=1"); START REPLICA" || die "server $1 can't follow server $2"
}
semi_clients() { gstatus $1 Rpl_semi_sync_${S}_clients; }
wait_for() { local end=$((SECONDS + $1)); shift; until "$@" >/dev/null 2>&1; do [ $SECONDS -lt $end ] || return 1; sleep 0.3; done; }   # wait_for SECONDS COMMAND
has_clients() { [ "$(semi_clients $1)" = "$2" ]; }

group_cnf() {   # group_cnf N MEMBERS
   cat <<C
plugin-load-add=group_replication.so
loose-group_replication_group_name=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
loose-group_replication_local_address=10.9.0.$1:33061
loose-group_replication_group_seeds=$(for i in $2; do printf '10.9.0.%s:33061,' $i; done | sed 's/,$//')
loose-group_replication_start_on_boot=OFF
loose-group_replication_recovery_get_public_key=ON
C
}
online() { ask $1 "SELECT COUNT(*) FROM performance_schema.replication_group_members WHERE member_state='ONLINE'"; }
has_online() { [ "$(online $1)" = "$2" ]; }
members() { quick $1 3 "SELECT GROUP_CONCAT(CONCAT(SUBSTRING_INDEX(member_host, '.', -1), '=', member_state, IF(member_role='PRIMARY', ' (primary)', '')) ORDER BY member_host SEPARATOR ', ') FROM performance_schema.replication_group_members"; }
start_group() {
   local i first=$1 change="CHANGE REPLICATION SOURCE TO SOURCE_USER='repl', SOURCE_PASSWORD='repl' FOR CHANNEL 'group_replication_recovery'"
   GROUP="$*"
   [ -z "${OLD_MYSQL:-}" ] || change="CHANGE MASTER TO MASTER_USER='repl', MASTER_PASSWORD='repl' FOR CHANNEL 'group_replication_recovery'"
   for i in $GROUP; do
      q $i -e "$change" 2>/dev/null
      [ $i != $first ] || q $i -e "SET GLOBAL group_replication_bootstrap_group=ON"
      q $i -e "START GROUP_REPLICATION" || { tail -5 "$D/n$i.err"; die "server $i did not join the group"; }
      [ $i != $first ] || q $i -e "SET GLOBAL group_replication_bootstrap_group=OFF"
   done
   wait_for 60 has_online $first $#
   check "All $# members are in the group" "a member that never joined would look like one that failed" "members online" "$(online $first)" $#
   check "Server $first is the primary" "the clients write there" "the primary" \
      "$(ask $first "SELECT GROUP_CONCAT(SUBSTRING_INDEX(member_host, '.', -1)) FROM performance_schema.replication_group_members WHERE member_role='PRIMARY'")" $first
}
start_tailer() {   # binlogsrv refuses to run as root, and we look like root in here
   mkdir -p "$D/t$1"
   on $1 unshare -U --map-user=1000 --map-group=1000 "$LAB/build/binlogsrv/binlogsrv-patched" \
      --mysql_source_host 10.9.0.$2 --mysql_source_port 3306 --mysql_user repl --mysql_pass repl --semi_sync_replica_enabled \
      --source_retry_interval 1s --auto_start_replica --data_dir "$D/t$1" --port 3000 --auto_start_server \
      --mysql_serve_bind_address=0.0.0.0 --mysql_serve_port 33060 --server_id 10$1 --log_dir "$D/t$1" --alsologtostderr >"$D/tailer$1.log" 2>&1 & disown
}
make_table() { q 1 -e "CREATE DATABASE lab; CREATE TABLE lab.t (id VARCHAR(20) PRIMARY KEY); CREATE TABLE lab.big (id INT, part INT, payload LONGBLOB, PRIMARY KEY (id, part))" || die "could not create the tables"; }
setup_line() { echo; echo "Servers are up: MySQL $(ask 1 'SELECT VERSION()'), sync_binlog=$(ask 1 'SELECT @@sync_binlog'), innodb_flush_log_at_trx_commit=$(ask 1 'SELECT @@innodb_flush_log_at_trx_commit')"; }

start_load() {   # a client notes a key only after the server said OK. One that is thrown out connects again
   local c
   : >"$D/bigacks"
   for c in $(seq "$CLIENTS"); do
      ( for a in $(seq 1000); do
           [ ! -e "$D/stop" ] || break
           n=0
           while [ ! -e "$D/stop" ]; do
              n=$((n + 1))
              echo "SET @a = SYSDATE(6); INSERT INTO lab.t VALUES ('$c/$a/$n'); SELECT '$c/$a/$n', UNIX_TIMESTAMP(SYSDATE(6)), TIMESTAMPDIFF(MICROSECOND, @a, SYSDATE(6)); DO SLEEP($PAUSE);"
           done | q 1 -BN --unbuffered >>"$D/acks.$c" 2>>"$D/clients.log"
           sleep 0.5
        done ) 2>/dev/null & disown
   done
}
# The clients are killed. Otherwise they would first work through the hundreds of statements that wait in their pipes,
# and new answers would arrive while we count. Only the clients run with --unbuffered. An answer that isn't noted isn't counted.
stop_load() {
   [ $$ = 1 ] || die "stop_load only works inside private_net"
   touch "$D/stop"
   while pkill -9 -f -- '--unbuffered$'; do sleep 0.1; done
}
tally() { python3 "$NETDIR/tally.py" "$D" "$@"; }
# big_write ID MEGABYTES [SERVER]: one large transaction
big_write() {
   q ${3:-1} -e "INSERT INTO lab.big WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<$(($2 * 10))) SELECT $1, i, REPEAT('x', 100000) FROM n" 2>>"$D/clients.log" &&
      printf 'big/%s\t%s\t0\n' "$1" "$(now)" >>"$D/bigacks"
}
# lost N: how many writes that a client was told are committed does server N not have? Sets LOST and ANSWERED
lost() {
   ask $1 "SELECT id FROM lab.t UNION ALL SELECT CONCAT('big/', id) FROM lab.big GROUP BY id HAVING COUNT(*) >= 100" >"$D/held$1" || die "could not read server $1"
   [ -s "$D/held$1" ] || die "server $1 has no rows at all, so counting would prove nothing"
   read -r LOST ANSWERED < <(tally missing "$D/held$1")
}

kill_process() { pkill -9 -f "defaults-file=$D/n$1.cnf"; pkill -9 -f "data_dir $D/t$1 "; return 0; }
kill_machine() { local i; for i in "$@"; do node_down $i; done; for i in "$@"; do kill_process $i; done; }

received() {   # everything server N has, applied or not. CHANNEL is set for a group
   ask $1 "SELECT TRIM(BOTH ',' FROM CONCAT(@@gtid_executed, ',', IFNULL((SELECT received_transaction_set FROM performance_schema.replication_connection_status WHERE channel_name='${CHANNEL:-}'), '')))" | tr -d '\n'
}
apply_all() {   # let server N finish applying what it received
   [ "$(ask $1 "SELECT WAIT_FOR_EXECUTED_GTID_SET('$(received $1)', 90)")" = 0 ] || die "server $1 did not finish applying what it had received"
}
first_write() {   # first_write SECONDS SERVER...: tries a write on each until one is accepted. Sets NEW, and WHEN
   local end=$(($(date +%s) + $1)) i w=(); shift
   NEW= WHEN=; rm -f "$D"/won.*
   for i in "$@"; do
      ( n=0; while [ "$(date +%s)" -lt $end ] && ! ls "$D"/won.* >/dev/null 2>&1; do
           n=$((n + 1)); timeout 3 "$B/bin/mysql" --no-defaults -uroot -S /run/n$i.sock -e "INSERT INTO lab.t VALUES ('try/$i/$n/$RANDOM')" >/dev/null 2>&1 && { now >"$D/won.$i"; break; }; sleep 0.2
        done ) & w+=($!)
   done
   wait "${w[@]}"
   NEW=$(ls -tr "$D"/won.* 2>/dev/null | head -1)
   [ -z "$NEW" ] || { WHEN=$(cat "$NEW"); NEW=${NEW##*.}; }
}
force_group() {   # a person tells the survivors that they are the whole group
   local s; s=$(for i in "$@"; do printf '10.9.0.%s:33061,' $i; done)
   echo "   server $1> SET GLOBAL group_replication_force_members='${s%,}'"
   timeout 120 "$B/bin/mysql" --no-defaults -uroot -S /run/n$1.sock -e "SET GLOBAL group_replication_force_members='${s%,}'" || die "forcing the group did not finish"
   first_write 60 "$@"
}
