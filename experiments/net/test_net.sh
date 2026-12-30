#!/usr/bin/env bash
# Checks the private networks by themselves: delay, loss, speed, and pulling a cable. Starts no database server. Takes 20 seconds.
# Usage: test_net.sh        NET=netem and NET=relay test the two ways to make a delay
# BREAK=link makes one link too fast. The run must then refuse to start.
source "$(dirname "$0")/../lib.sh"
NEED_MB=50
source "$LABDIR/experiments/net-lib.sh"
get_ready() { mkdir -p "$LAB/build"; }
private_net "$@"
intro "Do the private networks do what the experiments ask of them?" <<TXT
Setup:    four empty machines. 1 and 2 are 1 millisecond apart. 3 and 4 are 80 milliseconds from everybody.
          No MySQL runs. Small programs send bytes and measure them.
TXT
rtt() { [ $1$2 = 12 ] || [ $1$2 = 21 ] && echo 1 || echo 80; }
trip() { on $1 timeout 20 python3 "$NETDIR/peer.py" rtt 5555 10.9.0.$1 10.9.0.$2; }
net_up 1 2 3 4
check_links
check "Every pair has the distance that was asked for" "a missing delay would make every timing wrong" "check_links accepted them" yes yes
peers_up
step "Change one distance while it runs"
set_links 1 2 delay=20; t=$(trip 1 2)
check "1 and 2 are now 40 milliseconds apart" "the slow zone in experiment 22 works like this" "$t is between 38 and 44" "$(yesno is "$t > 38 && $t < 44")" yes
t=$(trip 3 4)
check "The other links didn't change" "a fault has to hit only what it names" "3 to 4, $t, is between 78 and 84" "$(yesno is "$t > 78 && $t < 84")" yes
set_links 1 2 delay=0.5
step "Cap the speed"
set_links 1 2 speed=2000000; v=$(speed_between 2 1 6000000)
check "The link carries 2 megabytes per second" "experiment 23 depends on a slow link" "$v bytes per second is within 15 percent" "$(yesno is "$v > 1700000 && $v < 2300000")" yes
set_links 1 2 speed=0; v=$(speed_between 2 1 60000000)
check "Without the cap it is fast again" "the cap has to come off" "$v bytes per second is more than 50 million" "$(yesno is "$v > 50000000")" yes
step "Lose packets"
resent() { on 1 awk '/^Tcp:/ { if (n++) print $(k); else for (i = 1; i <= NF; i++) if ($i == "RetransSegs") k = i }' /proc/net/snmp; }
set_links 1 2 loss=5; r=$(resent); v=$(speed_between 2 1 10000000); r=$(($(resent) - r))
check "5 percent loss makes the sender repeat itself" "that is what a lossy zone does" "it sent $r pieces again, more than 10" "$(yesno [ $r -gt 10 ])" yes
set_links 1 2 loss=100
check "100 percent loss is a cut" "experiment 26 cuts a region off like this" "1 can connect to 2" "$(yesno reach 1 2 5555)" no
check "The rest still works" "only that link was cut" "1 can connect to 3" "$(yesno reach 1 3 5555)" yes
set_links 1 2 loss=0
check "It heals" "a cut has to end" "1 can connect to 2" "$(yesno reach 1 2 5555)" yes
step "Pull a cable, and put it back"
node_down 3
check "Nobody reaches server 3" "a dead machine doesn't answer" "1 can connect to 3" "$(yesno reach 1 3 5555)" no
check "Server 3 still reaches itself" "a primary that is cut off keeps its own clients" "3 can connect to 3" "$(yesno reach 3 3 5555)" yes
node_up 3
check "Server 3 is back" "experiment 22 gives a stale server its network back" "1 can connect to 3 within 10 seconds" "$(for n in $(seq 5); do reach 1 3 5555 && break; done; yesno reach 1 3 5555)" yes
peers_down
finish "The networks do what the experiments ask. Delays were made by: $NET."
