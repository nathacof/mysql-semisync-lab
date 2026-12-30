# Private networks for the experiments that need one machine per server. Source it after lib.sh; do not run it.
#
# Every server gets a network of its own, with the address 10.9.0.N. Each pair of them has its own delay, loss and
# speed. Nothing listens on your real network, and nothing is left behind: it all lives in a private set of
# networks and processes that ends with the script.
#
#   private_net "$@"          first line of a script. Runs the script again inside
#   net_up NODE...            the networks. Needs a function rtt FROM TO, which prints the round trip in milliseconds,
#                             and SPEED, in bytes per second (0 = no limit)
#   check_links               measures every pair, and stops the run if one is wrong
#   set_link FROM TO WHAT=VALUE...   delay (one way, milliseconds), loss (percent), speed (bytes per second)
#   node_down N, node_up N    unplug a server's network
#
# NET=netem|relay             how the delays are made. The default is netem, or the relay if this kernel lacks netem
# BREAK=link                  makes one link four times too fast. The run must refuse to start
# RUNS=n                      runs the script n times, one after another, and prints the median of each number
NETDIR="$LABDIR/experiments/net"
WORK="$LAB/build/private-net"          # this run's data, deleted at the end
NEED_MB=${NEED_MB:-3000}

private_net() {
   [ -z "${INSIDE:-}" ] || { inside; return; }
   local tool free
   for tool in unshare ip tc flock curl python3; do
      command -v $tool >/dev/null || PATH=$PATH:/usr/sbin:/sbin command -v $tool >/dev/null || die "$tool is not installed"
   done
   export PATH=$PATH:/usr/sbin:/sbin
   if ! unshare -rnm --pid --fork --mount-proc true 2>/dev/null; then
      echo "ERROR: this system doesn't let you create private networks." >&2
      [ "$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null)" != 1 ] || cat >&2 <<'TXT'
Ubuntu 24.04 blocks them for ordinary users, to protect the kernel. You can choose one of these:
  1. Run this script as root in a virtual machine that you can throw away. This is the safest.
  2. Allow them until the next restart. This turns the protection off for every program on this machine:
       sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
     Put it back with the same command and a 1.
The lab doesn't change this setting for you.
TXT
      exit 1
   fi
   exec 9>"$LAB/.run-net.lock"
   flock -n 9 || die "another experiment with private networks is running in this folder"
   free=$(awk '/MemAvailable/ { print int($2 / 1024) }' /proc/meminfo)
   [ "$free" -ge "$NEED_MB" ] || die "only $free megabytes of memory are free, and this needs $NEED_MB. 'bash teardown.sh' stops the lab's cluster"
   get_ready
   # --kill-child: if this script is stopped from outside, everything inside goes with it
   [ "${RUNS:-1}" != 1 ] || INSIDE=1 exec unshare -rnm --pid --fork --kill-child --mount-proc bash "$0" "$@"
   local r all="$LAB/build/runs.txt" bad=0; : >"$all"
   for r in $(seq "$RUNS"); do
      echo; echo "######## run $r of $RUNS"
      INSIDE=1 unshare -rnm --pid --fork --kill-child --mount-proc bash "$0" "$@" | sed 's/^EXPERIMENT PASSED/run passed/' | tee -a "$all"
      [ "${PIPESTATUS[0]}" = 0 ] || bad=$((bad + 1))
   done
   echo; rule; echo "$((RUNS - bad)) of $RUNS runs passed. Each number: every run, then the median"
   python3 - "$all" <<'P'
import collections, re, sys
seen = collections.OrderedDict()
for line in open(sys.argv[1]):
    m = re.match(r"   NUMBER  (.*): (-?[0-9.]+)( .*)?$", line)
    if m: seen.setdefault((m[1], (m[3] or "").strip()), []).append(float(m[2]))
for (name, unit), v in seen.items():
    print("   MEDIAN  %s: %s -> %g %s" % (name, ", ".join("%g" % x for x in v), sorted(v)[(len(v) - 1) // 2], unit))
P
   [ $bad = 0 ] && echo "EXPERIMENT PASSED" || echo "FAILURES"
   exit $((bad > 0))
}

inside() {
   [ $$ = 1 ] || die "INSIDE is set, but this isn't a private process list. Don't set it yourself"
   rm -rf "$WORK"; mkdir -p "$WORK"
   mount -t tmpfs none /run || die "no private /run"
   ip link set lo up
   trap leave EXIT
   trap 'exit 130' INT TERM
}
leave() {   # we are process 1 in here, so this ends only what the experiment started
   local rc=$?
   [ $$ = 1 ] || return
   kill -9 -1 2>/dev/null
   if [ $rc != 0 ]; then
      rm -rf "$WORK.failed"; mkdir -p "$WORK.failed"
      cp "$WORK"/*.err "$WORK"/*.log "$WORK"/*.cnf "$WORK.failed/" 2>/dev/null &&
         echo "The servers' own logs are in $WORK.failed"
   fi
   rm -rf "$WORK"
}

# number NAME VALUE [UNIT]: something we measured and don't judge
number() { printf '   NUMBER  %s: %s%s\n' "$1" "$2" "${3:+ $3}"; }
yesno() { "$@" >/dev/null 2>&1 && echo yes || echo no; }
is() { awk "BEGIN { exit !($1) }"; }              # is "3.5 > 2"
now() { date +%s.%3N; }
add() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.3f", a + b }'; }
since() { awk -v a="$1" -v b="${2:-$(now)}" 'BEGIN { printf "%.1f", b - a }'; }
on() { local n=$1; shift; ip netns exec m$n "$@"; }   # on NODE COMMAND: run it on that machine

declare -A delay_ loss_ speed_
relay() { "$LAB/build/relay" ctl /run/relay.sock "$@"; }
kernel_can_delay() {   # tried on this private network's own loopback
   ip link add br0 type bridge 2>/dev/null || return 1
   ip link del br0
   tc qdisc add dev lo root handle 1: htb 2>/dev/null &&
      tc class add dev lo parent 1: classid 1:1 htb rate 10gbit 2>/dev/null &&
      tc qdisc add dev lo parent 1:1 netem delay 1ms 2>/dev/null
   local rc=$?; tc qdisc del dev lo root 2>/dev/null; return $rc
}
net_up() {
   local i j x half
   NODES="$*"
   if [ -z "${NET:-}" ]; then kernel_can_delay && NET=netem || NET=relay; fi
   for i in $NODES; do ip netns add m$i || die "no network for server $i"; done
   if [ $NET = netem ]; then
      ip link add br0 type bridge && ip link set br0 up || die "no bridge"
      for i in $NODES; do ip link add eth0 netns m$i type veth peer name p$i && ip link set p$i master br0 up || die "no link for server $i"; done
   else
      command -v gcc >/dev/null || die "this kernel has no netem, and gcc isn't installed to build the lab's own relay"
      [ "$LAB/build/relay" -nt "$NETDIR/relay.c" ] || gcc -O2 -o "$LAB/build/relay" "$NETDIR/relay.c" || die "could not build relay.c"
      "$LAB/build/relay" serve /run/relay.sock $NODES >/run/relay.out 2>&1 & disown
      for i in $(seq 50); do grep -q ready /run/relay.out && break; sleep 0.1; done
      grep -q ready /run/relay.out || die "the relay did not start: $(cat /run/relay.out)"
   fi
   for i in $NODES; do
      ip -n m$i addr add 10.9.0.$i/24 dev eth0 && ip -n m$i link set eth0 txqueuelen 20000 up && ip -n m$i link set lo up || die "no address for server $i"
   done
   for i in $NODES; do
      [ $NET = relay ] || on $i tc qdisc add dev eth0 root handle 1: htb || die "no shaping on server $i"
      for j in $NODES; do [ $i != $j ] || continue
         half=$(awk -v r="$(rtt $i $j)" 'BEGIN { print r / 2 }')
         [ "${BREAK:-}" != link ] || [ "$i $j" != "1 ${NODES##* }" ] || half=$(awk -v h=$half 'BEGIN { print h / 4 }')
         if [ $NET = netem ]; then
            x="on $i tc"
            $x class add dev eth0 parent 1: classid 1:$j htb rate 10gbit ceil 10gbit quantum 1514 &&
               $x qdisc add dev eth0 parent 1:$j handle $((10 + j)): netem delay 0ms limit 20000 &&
               $x filter add dev eth0 parent 1: protocol ip u32 match ip dst 10.9.0.$j/32 flowid 1:$j || die "could not shape $i to $j"
         fi
         set_link $i $j delay=$half loss=0 speed=${SPEED:-0} || die "could not delay $i to $j"
      done
   done
}
set_link() {
   local i=$1 j=$2 w rate=10gbit; shift 2
   for w in "$@"; do case $w in
      delay=*) delay_[$i,$j]=${w#*=} ;; loss=*) loss_[$i,$j]=${w#*=} ;; speed=*) speed_[$i,$j]=${w#*=} ;; *) return 1 ;; esac; done
   if [ $NET = relay ]; then
      relay link $i $j "$(awk -v d="${delay_[$i,$j]}" 'BEGIN { print int(d * 1000) }')" "${loss_[$i,$j]}" "${speed_[$i,$j]}"; return
   fi
   [ "${speed_[$i,$j]}" = 0 ] || rate=$((speed_[$i,$j] * 8))bit
   on $i tc class change dev eth0 parent 1: classid 1:$j htb rate $rate ceil $rate quantum 1514 &&
      on $i tc qdisc change dev eth0 parent 1:$j handle $((10 + j)): netem delay "${delay_[$i,$j]}ms" loss "${loss_[$i,$j]}%" limit 20000
}
# set_links "FROM..." "TO..." WHAT=VALUE...: both directions
set_links() {
   local a=$1 b=$2 i j; shift 2
   for i in $a; do for j in $b; do [ $i = $j ] || { set_link $i $j "$@" && set_link $j $i "$@"; } || die "could not change the link $i to $j"; done; done
}
node_down() { if [ $NET = relay ]; then relay down $1; else ip link set p$1 down; fi; }
node_up()   { if [ $NET = relay ]; then relay up $1; else ip link set p$1 up; fi; }
reach() { on $1 timeout 2 bash -c "exec 3<>/dev/tcp/10.9.0.$2/$3" 2>/dev/null; }   # reach FROM TO PORT
bytes_sent() { ip -n m$1 -s -j link show eth0 | python3 -c 'import json, sys; print(json.load(sys.stdin)[0]["stats64"]["tx"]["bytes"])'; }

# how many pieces server N had to send again, since it started
resent() { on $1 awk '/^Tcp:/ { if (n++) print $(k); else for (i = 1; i <= NF; i++) if ($i == "RetransSegs") k = i }' /proc/net/snmp; }

peers=()
peers_up() { local i; for i in $NODES; do on $i python3 "$NETDIR/peer.py" serve 5555 & peers+=($!); done; sleep 0.7; }
peers_down() { pkill -f "$NETDIR/peer.py serve"; wait "${peers[@]}" 2>/dev/null; peers=(); }   # by name: $! is only the shell around it
speed_between() { on $1 python3 "$NETDIR/peer.py" rate 5555 10.9.0.$1 10.9.0.$2 "$3"; }   # speed_between TO FROM BYTES
check_links() {
   local i j want got bad= w=()
   peers_up
   for i in $NODES; do for j in $NODES; do
      [ $i -ge $j ] || { on $i python3 "$NETDIR/peer.py" rtt 5555 10.9.0.$i 10.9.0.$j >/run/rtt.$i.$j & w+=($!); }
   done; done; wait "${w[@]}"
   for i in $NODES; do for j in $NODES; do [ $i -lt $j ] || continue
      want=$(rtt $i $j) got=$(cat /run/rtt.$i.$j)
      is "${got:-0} > $want * 0.9 && ${got:-0} < $want * 1.1 + 1" || bad="$bad
   server $i to $j: asked for $want milliseconds, measured ${got:-nothing}"
      echo "$want ${got:-0}"
   done; done >/run/links
   # the loop above runs in this shell, so bad is set
   peers_down
   [ -z "$bad" ] || die "a link isn't what was asked for, so this run would prove nothing:$bad"
   echo "Links, measured before anything starts (delays made by $([ $NET = netem ] && echo "the kernel's netem" || echo "the lab's relay.c")):"
   sort -n /run/links | awk '{ if (!($1 in n)) { order[++k] = $1; lo[$1] = $2 } if ($2 < lo[$1]) lo[$1] = $2; if ($2 > hi[$1]) hi[$1] = $2; n[$1]++ }
      END { for (i = 1; i <= k; i++) printf "   %d with a round trip of %s milliseconds: measured %.2f to %.2f\n", n[order[i]], order[i], lo[order[i]], hi[order[i]] }'
}
