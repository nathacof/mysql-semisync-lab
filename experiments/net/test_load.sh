#!/usr/bin/env bash
# Checks that the load really stops when an experiment says stop. Starts no database server: a small program stands in
# for the mysql client, and answers every statement. Takes 10 seconds.
# Without this, clients work through what is still in their pipe, and the counts go on growing while they are compared.
source "$(dirname "$0")/../lib.sh"
NEED_MB=50 CLIENTS=4
source "$LABDIR/experiments/net-lib.sh"
source "$LABDIR/experiments/servers-lib.sh"
get_ready() {
   export MYSQL_BASE="$LAB/build/stand-in"; mkdir -p "$MYSQL_BASE/bin"
   cat >"$MYSQL_BASE/bin/mysql" <<'P'
#!/usr/bin/env python3
import re, sys, time
for line in sys.stdin:
    print(re.search(r"VALUES \('(.*?)'\)", line)[1], "%.6f" % time.time(), 1000, sep="\t", flush=True)
    time.sleep(0.02)
P
   chmod +x "$MYSQL_BASE/bin/mysql"
}
private_net "$@"
intro "Does the load stop when it is told to?" <<TXT
Setup:    $CLIENTS clients. The stand-in for mysql answers a statement every 20 milliseconds. There is no server.
TXT
answers() { cat "$D"/acks.* | wc -l; }
step "Start the load, and stop it after 2 seconds"
start_load; sleep 2; a=$(answers)
check "The clients are working" "a load that never ran also stops" "answers after 2 seconds, more than 100" "$(yesno [ $a -gt 100 ])" yes
stop_load; a=$(answers); sleep 3; b=$(answers)
check "Nothing is answered after the stop" "rows that arrive while they are counted look like lost rows" "answers in the 3 seconds after stop_load" "$((b - a))" 0
check "Every noted answer is whole" "half a line would be counted as a write" "lines that don't have 3 fields" "$(cat "$D"/acks.* | awk -F'\t' 'NF != 3' | wc -l)" 0
finish "When stop_load returns, the clients are gone."
