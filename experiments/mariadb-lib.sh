# MariaDB servers for experiments 28 and 29. Source it after lib.sh; do not run it.
# They run beside the MySQL sandbox, on 127.0.0.1 ports 23401 to 23403, and are deleted at the end.
#   mariadb_servers 12.3|10.11 p r1 [r2]    downloads MariaDB (about 400 megabytes) if it isn't there, then starts one
#                                           primary (p) and replicas that use GTID
MDIR="$LAB/mariadb-run"

get_mariadb() {
   local v sum tar
   case $1 in
      12.3)  v=12.3.4   sum=26868ab54e3fffa822ffe433537e9c6dde0bdaa45f45a83ef43bd72e29b58baa ;;
      10.11) v=10.11.20 sum=3e28539f79de3ca9df72f4a4b93f9092eb4f05a9648391ddf37c44fb4ed84727 ;;
      *) die "MariaDB version: 12.3 or 10.11" ;;
   esac
   tar="mariadb-$v-linux-systemd-x86_64.tar.gz"; MB="$LAB/mariadb/$v"
   [ -x "$MB/bin/mariadbd" ] && return
   mkdir -p "$LAB/downloads" "$LAB/mariadb"
   [ -f "$LAB/downloads/$tar" ] || curl -fsSL -o "$LAB/downloads/$tar" \
      "https://archive.mariadb.org/mariadb-$v/bintar-linux-systemd-x86_64/$tar" || die "could not download $tar"
   echo "$sum  $LAB/downloads/$tar" | sha256sum --check --quiet || die "bad checksum: $LAB/downloads/$tar"
   rm -rf "$MB.tmp"; mkdir "$MB.tmp"
   tar -xzf "$LAB/downloads/$tar" -C "$MB.tmp" --strip-components=1 --exclude='*/mariadb-test' || die "could not unpack $tar"
   mv "$MB.tmp" "$MB"
   local missing; missing=$(ldd "$MB/bin/mariadbd" "$MB/bin/mariadb" | grep 'not found' || true)
   [ -z "$missing" ] || { rm -rf "$MB"; die "MariaDB has missing libraries:
$missing"; }
}

mariadb_stop() {
   local f
   for f in "$MDIR"/*.pid; do [ ! -f "$f" ] || kill -9 "$(cat "$f")" 2>/dev/null; done
   rm -rf "$MDIR"
}

mariadb_servers() {
   local n i=0 user; user=$(id -un)
   get_mariadb "$1"; shift
   mariadb_stop; mkdir -p "$MDIR"; sb=$MDIR
   trap mariadb_stop EXIT
   for n in "$@"; do
      i=$((i + 1))
      mkdir "$MDIR/$n-tmp"    # its own: a server that starts deletes temporary tables in its tmpdir, and another one may be using them
      cat >"$MDIR/$n.cnf" <<CNF
[mariadbd]
user=$user
basedir=$MB
datadir=$MDIR/$n-data
tmpdir=$MDIR/$n-tmp
socket=$MDIR/$n.sock
pid-file=$MDIR/$n.pid
log-error=$MDIR/$n.err
bind-address=127.0.0.1
skip-name-resolve
port=$((23400 + i))
server-id=$i
report-host=127.0.0.1
log-bin=binlog
log-slave-updates=ON
gtid-strict-mode=ON
innodb-buffer-pool-size=64M
read-only=$([ $n = p ] && echo OFF || echo ON)
CNF
      printf '#!/bin/sh\nexec "%s/bin/mariadb" --no-defaults -S "%s/%s.sock" "$@"\n' "$MB" "$MDIR" $n >"$MDIR/$n"
      chmod +x "$MDIR/$n"
      "$MB/scripts/mariadb-install-db" --no-defaults --user="$user" --basedir="$MB" --datadir="$MDIR/$n-data" --tmpdir="$MDIR/$n-tmp" \
         --auth-root-authentication-method=normal --skip-test-db >"$MDIR/$n.install" 2>&1 || { tail -5 "$MDIR/$n.install"; die "server $n did not initialize"; }
      "$MB/bin/mariadbd" --defaults-file="$MDIR/$n.cnf" >/dev/null 2>&1 &
      disown
   done
   for n in "$@"; do wait_until 60 $n 'SELECT 1' || { tail -5 "$MDIR/$n.err"; die "server $n did not start"; }; done
   # The replicas start from nothing, so they fetch these accounts and tables too.
   p "CREATE USER repl@'127.0.0.1' IDENTIFIED BY 'repl_lab_only'; GRANT REPLICATION SLAVE ON *.* TO repl@'127.0.0.1';
      CREATE DATABASE lab; CREATE TABLE lab.t (id INT PRIMARY KEY)"
   for n in "$@"; do
      [ $n != p ] || continue
      $n "CHANGE MASTER TO MASTER_HOST='127.0.0.1', MASTER_PORT=23401, MASTER_USER='repl', MASTER_PASSWORD='repl_lab_only',
          MASTER_CONNECT_RETRY=2, MASTER_USE_GTID=slave_pos; START REPLICA"
      wait_until 30 applied_all $n || die "replica $n did not catch up"
   done
   echo; echo "Setup as read from the running servers (MariaDB $(p 'SELECT VERSION()'), GTID replication, no semi-sync):"
   for n in "$@"; do echo "   $n: port $($n 'SELECT @@port'), read_only $($n 'SELECT @@global.read_only')"; done
}

# rstatus NODE FIELD: one field of the replica's own status
rstatus()      { "$sb/$1" -u root -e 'SHOW REPLICA STATUS\G' | awk -v f="$2:" '$1 == f {print $2}'; }
threads()      { echo "receiving=$(rstatus $1 Slave_IO_Running), applying=$(rstatus $1 Slave_SQL_Running)"; }
received_all() { [ "$(rstatus $1 Gtid_IO_Pos)" = "$(p 'SELECT @@gtid_binlog_pos')" ]; }
applied_all()  { [ "$($1 'SELECT @@gtid_slave_pos')" = "$(p 'SELECT @@gtid_binlog_pos')" ]; }
kill_mariadb() { local pid; pid=$(cat "$MDIR/$1.pid"); echo "   kill -9 mariadbd on $1 (pid $pid)"; kill -9 "$pid"; }
