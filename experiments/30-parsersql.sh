#!/usr/bin/env bash
# Does the Python package parsersql-python read a server's general log correctly?
# Usage: 30-parsersql.sh mysql-8.4|mysql-9.7|percona-8.0|mariadb-10.11|typo
#   a server   starts it, runs about 60,000 mixed statements over 8 connections, and compares every entry that the
#              package reads from the log file with the server's own table, mysql.general_log
#   typo       no server: gives "SELEC 1" to ParserSQL itself, and then to the package
# STATEMENTS=60000 sets how many. Each server is a separate download, runs by itself on a socket, and is deleted at the end.
# Needs Python 3.11 or newer with venv, curl and xz. The typo mode also needs git and g++.
source "$(dirname "$0")/lib.sh"
mode=${1:-} STATEMENTS=${STATEMENTS:-60000}
HERE="$LABDIR/experiments" RUN="$LAB/parsersql-run" VENV="$LAB/build/parsersql-venv"
PACKAGE=parsersql-python==0.1.0
case $mode in
   mysql-8.4)     v=mysql-8.4.8     sum=8ad430f3f6c63d5ae3d10fb76cf8bd73d7a91143a21d1b5e4c6bf701910a0ef0
                  url=https://cdn.mysql.com/archives/mysql-8.4/mysql-8.4.8-linux-glibc2.28-x86_64-minimal.tar.xz ;;
   mysql-9.7)     v=mysql-9.7.1     sum=799a2c740056979721af49d56c6176ed7f8ffbc31c8f4fcbf13baae77efb7701
                  url=https://cdn.mysql.com/archives/mysql-9.7/mysql-9.7.1-linux-glibc2.28-x86_64-minimal.tar.xz ;;
   percona-8.0)   v=percona-8.0.45  sum=f9de695f577e1c81ade6ec1891290258c9d9c043ac7b3e086879838b21233679
                  url=https://downloads.percona.com/downloads/Percona-Server-8.0/Percona-Server-8.0.45-36/binary/tarball/Percona-Server-8.0.45-36-Linux.x86_64.glibc2.35-minimal.tar.gz ;;
   mariadb-10.11) v=mariadb-10.11.20 sum=3e28539f79de3ca9df72f4a4b93f9092eb4f05a9648391ddf37c44fb4ed84727
                  url=https://archive.mariadb.org/mariadb-10.11.20/bintar-linux-systemd-x86_64/mariadb-10.11.20-linux-systemd-x86_64.tar.gz ;;
   typo) ;;
   *) die "usage: $0 mysql-8.4|mysql-9.7|percona-8.0|mariadb-10.11|typo" ;;
esac

get_package() {
   [ -x "$VENV/bin/python" ] || python3 -m venv "$VENV" || die "could not make $VENV. On Ubuntu: sudo apt install python3-venv"
   "$VENV/bin/pip" install -q --disable-pip-version-check "$PACKAGE" || die "could not install $PACKAGE"
   note "package: $("$VENV/bin/pip" list --disable-pip-version-check 2>/dev/null | awk '/^parsersql/ {print $1, $2}') from PyPI, $("$VENV/bin/python" --version)"
   note "loaded from: $("$VENV/bin/python" -c 'import parsersql; print(parsersql.__file__)')"
}

if [ $mode = typo ]; then
   intro "Who notices that SELEC 1 is not a query?" <<TXT
Question: a script has a typo in its SQL. Does the parser say so?
Setup:    ParserSQL 1.2.0, compiled here with nothing around it, and $PACKAGE from PyPI. No server.
Steps:    give "SELEC 1" to both, and "SELECT 1" to both as a control.
TXT
   get_package
   src="$LAB/build/ParserSQL" want=355490aec5d4bb46b1515fe8df37769dc41c48ef
   [ -d "$src/.git" ] || git -c advice.detachedHead=false clone -q --depth 1 --branch v1.2.0 https://github.com/ProxySQL/ParserSQL "$src" || die "could not clone ParserSQL"
   [ "$(git -C "$src" rev-parse HEAD)" = $want ] || die "$src is not v1.2.0 ($want)"
   g++ -std=c++17 -O1 -I"$src/include" "$HERE/30-parsersql-typo.cpp" "$src"/src/sql_parser/{arena,parser,mysql_statement_shape}.cpp \
      -o "$LAB/build/parsersql-typo" || die "could not compile"
   package() { "$VENV/bin/python" -c 'import sys, parsersql
try: print(parsersql.parse(sys.argv[1], dialect="mysql").type)
except parsersql.ParseError as e: print(f"ParseError: {e}")' "$1"; }
   step "Ask ParserSQL itself"
   check "A real query is OK" "this is the control" 'ParserSQL, "SELECT 1"' "$("$LAB/build/parsersql-typo" "SELECT 1")" "status=OK type=SELECT"
   check "The typo is OK too" "a script that checks only the status accepts it" 'ParserSQL, "SELEC 1"' "$("$LAB/build/parsersql-typo" "SELEC 1")" "status=OK type=UNKNOWN"
   step "Ask the package"
   check "A real query parses" "this is the control" 'package, "SELECT 1"' "$(package "SELECT 1")" SELECT
   check "The typo is an error" "nobody has to remember to look at the type" 'package, "SELEC 1"' "$(package "SELEC 1")" "ParseError: SQL not understood at byte 6"
   finish "ParserSQL reports OK for SELEC 1, with the type UNKNOWN. The package raises ParseError."
fi

intro "Does the package read every entry of a general log? ($v)" <<TXT
Question: a general log is text, and one entry can cover many lines. Does the package find every entry, whole?
Setup:    one $v server that writes its general log twice: to a file, and to its own table mysql.general_log.
Steps:    run about $STATEMENTS mixed statements over 8 connections; read the file with the package; compare it with the
          table, connection by connection. Then damage a copy of the file, to prove that the comparison notices.
Not here: a string with a line break followed by text that looks like a new log entry. No reader can tell those apart.
TXT
get_package

# ---- the server ----------------------------------------------------------------------------------------------------
B="$LAB/parsersql-servers/$v"
if [ ! -d "$B" ]; then
   tar="$LAB/downloads/${url##*/}"; mkdir -p "$LAB/downloads" "$LAB/parsersql-servers"
   [ -f "$tar" ] || { curl -fsSL -o "$tar.part" "$url" && mv "$tar.part" "$tar"; } || die "could not download $url"
   echo "$sum  $tar" | sha256sum --check --quiet || die "bad checksum: $tar"
   rm -rf "$B.tmp"; mkdir "$B.tmp"
   tar -xf "$tar" -C "$B.tmp" --strip-components=1 --exclude='*/mariadb-test' --exclude='*/mysql-test' || die "could not unpack $tar"
   mv "$B.tmp" "$B"
fi
case $mode in mariadb*) D=mariadbd C=mariadb ;; *) D=mysqld C=mysql ;; esac
if ldd "$B/bin/$D" | grep 'libaio.so.1 => not found' >/dev/null; then   # Ubuntu 24.04 has it under another name
   t64=$(ldconfig -p | awk '/libaio\.so\.1t64/ {print $NF; exit}'); [ -n "$t64" ] || die "libaio is missing: sudo apt install libaio1t64"
   mkdir -p "$B/lab-lib"; ln -sf "$t64" "$B/lab-lib/libaio.so.1"
fi
export LD_LIBRARY_PATH="$B/lab-lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
missing=$(ldd "$B/bin/$D" "$B/bin/$C" | grep 'not found' || true); [ -z "$missing" ] || die "$v has missing libraries: $missing"

server=
stop() { [ -z "$server" ] || { kill -9 $server; wait $server; } 2>/dev/null; rm -rf "$RUN"; }
rm -rf "$RUN"; mkdir -p "$RUN"; trap stop EXIT
SOCK="$RUN/s"; [ ${#SOCK} -lt 100 ] || die "the path $SOCK is too long for a socket"
client() { "$B/bin/$C" --no-defaults -u root -S "$SOCK" --default-character-set=utf8mb4 "$@"; }
common=(--no-defaults --user="$(id -un)" --basedir="$B" --datadir="$RUN/data")
if [ $C = mariadb ]; then
   "$B/scripts/mariadb-install-db" "${common[@]}" --auth-root-authentication-method=normal --skip-test-db >"$RUN/init" 2>&1
else "$B/bin/$D" "${common[@]}" --initialize-insecure >"$RUN/init" 2>&1; extra=(--mysqlx=OFF); fi || { tail -5 "$RUN/init"; die "$v did not initialize"; }
# The log is on from the first moment, in both places, so neither has an entry that the other missed.
"$B/bin/$D" "${common[@]}" "${extra[@]}" --socket="$SOCK" --skip-networking --innodb-buffer-pool-size=64M --character-set-server=utf8mb4 \
   --log-output=FILE,TABLE --general-log=ON --general-log-file="$RUN/general.log" >"$RUN/err" 2>&1 & server=$!
wait_until 90 client -e "SELECT 1" || { tail -5 "$RUN/err"; die "$v did not start"; }
note "server: $(client -BNe 'SELECT CONCAT(VERSION(), ", log_output=", @@log_output)')"

# ---- the load ------------------------------------------------------------------------------------------------------
step "Run the statements" "8 connections at a time. Each one ends after about 500 statements, and a new one starts."
"$VENV/bin/python" "$HERE/30-parsersql.py" load "$RUN/sql" "$STATEMENTS"
client <"$RUN/sql/schema.sql" || die "could not create the tables"
start=$SECONDS writers=()
for c in 0 1 2 3 4 5 6 7; do
   # --force: some statements are wrong on purpose, because servers log those too. --comments: keep comments in the SQL.
   for f in "$RUN/sql/$c"-*.sql; do client --force --comments shop <"$f" >/dev/null 2>>"$RUN/errors-$c"; done & writers+=($!)
done
wait "${writers[@]}"
note "took $((SECONDS - start)) seconds; $(cat "$RUN"/errors-* | grep -c '^ERROR') statements were refused by the server, as planned"
client -e "SET GLOBAL general_log = OFF"
client -BNe "SELECT thread_id, command_type, HEX(argument) FROM mysql.general_log" >"$RUN/table.tsv" || die "could not read mysql.general_log"

# ---- the comparison ------------------------------------------------------------------------------------------------
compare() { "$VENV/bin/python" "$HERE/30-parsersql.py" compare "$1" "$RUN/table.tsv" >"$RUN/result" || { cat "$RUN/result"; die "the comparison crashed"; }; sed 's/^/   /' "$RUN/result"; }
got()     { sed -n "s/^$1=//p" "$RUN/result"; }
step "Compare the file with the table"
compare "$RUN/general.log"
echo "SUMMARY server=$v entries=$(got in_table) matched=$(got matched) only_in_table=$(got only_in_table) only_in_file=$(got only_in_file)"
check "The load was large enough" "a comparison of an empty log would pass too" "at least $STATEMENTS entries in the server's table" "$([ "$(got in_table)" -ge "$STATEMENTS" ] && echo yes || echo no)" yes
check "Nothing is missing" "an entry that the reader skips is a query you never hear about" "entries only in the server's table" "$(got only_in_table)" 0
check "Nothing is invented" "an entry that is cut in two shows up as a query nobody ran" "entries only in what the package read" "$(got only_in_file)" 0
check "The order is right" "the entries of one connection tell what it did, step by step" "connections with entries in another order" "$(got out_of_order)" 0
check "No value is left in a digest" "every string in the load holds the word PLANTED, so a digest with that word leaks a value" "digests with a planted value" "$(got leaks)" 0

step "Damage a copy: remove one entry, and change one character in another"
"$VENV/bin/python" "$HERE/30-parsersql.py" damage "$RUN/general.log" "$RUN/damaged.log" || die "could not damage the copy"
compare "$RUN/damaged.log"
check "The comparison finds both" "a check that can't fail proves nothing" "entries only in the server's table" "$(got only_in_table)" 2
check "It knows which one was changed" "the removed entry is gone, and the changed one is there with other text" "entries only in what the package read" "$(got only_in_file)" 1
finish "Every entry that $v wrote to its log file came out of the package whole, with the same connection, command and text as in the server's own table."
