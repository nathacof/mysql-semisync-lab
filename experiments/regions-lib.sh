# The seven layouts of the 400-level posts, and the takeover that semi-sync needs. Source it; do not run it.
# It needs LAYOUT, and sources net-lib.sh and servers-lib.sh itself.
#
#   alone            one server that waits for nobody
#   tailers          primary 1 and log tailers 2 and 3 in region A, one yes needed. Replica 4 and its tailers 5 and 6 in B
#   far-replica      primary 1 in A. Semi-sync replicas 2 in B and 3 in C, one yes needed
#   stretched        a group with one server in each of the regions A, B and C
#   five             a group of five: 1, 2 and 3 in A, 4 in B, 5 in C
#   five-one-leader  the same, with group_replication_paxos_single_leader = ON
#   group-and-copy   a group of three in A, and an asynchronous replica 4 in B
RTT=${RTT:-80} GROUP= TAILERS= SINGLE=OFF REGION=()
case ${LAYOUT:-} in
   alone)       REGION=([1]=A); MYSQLS="1"; about="one server that waits for nobody" ;;
   tailers)     REGION=([1]=A [2]=A [3]=A [4]=B [5]=B [6]=B); MYSQLS="1 4" TAILERS="2 3 5 6" TAILER=1
                about="primary 1 and log tailers 2 and 3 in region A. Replica 4 and its own tailers 5 and 6 in B" ;;
   far-replica) REGION=([1]=A [2]=B [3]=C); MYSQLS="1 2 3"; about="primary 1 in region A, semi-sync replica 2 in B and 3 in C" ;;
   stretched)   REGION=([1]=A [2]=B [3]=C); MYSQLS="1 2 3" GROUP="1 2 3"; about="a group with one server in each of the regions A, B and C" ;;
   five|five-one-leader)
                REGION=([1]=A [2]=A [3]=A [4]=B [5]=C); MYSQLS="1 2 3 4 5" GROUP="1 2 3 4 5"
                about="a group of five servers: 1, 2 and 3 in region A, 4 in B, 5 in C"
                [ $LAYOUT = five ] || { SINGLE=ON; about="$about. One consensus leader"; } ;;
   group-and-copy) REGION=([1]=A [2]=A [3]=A [4]=B); MYSQLS="1 2 3 4" GROUP="1 2 3"; about="a group of three in region A, and an asynchronous replica 4 in B" ;;
   *) die "no layout named '${LAYOUT:-}'. The layouts: alone tailers far-replica stretched five five-one-leader group-and-copy" ;;
esac
NEED_MB=${NEED_MB:-$((600 * $(wc -w <<<"$MYSQLS")))}
source "$LABDIR/experiments/net-lib.sh"
source "$LABDIR/experiments/servers-lib.sh"

[ "${BREAK:-}" != near ] || for i in ${!REGION[*]}; do REGION[$i]=A; done
rtt() { [ "${REGION[$1]}" = "${REGION[$2]}" ] && echo 1 || echo "$RTT"; }
in_region() { local i; for i in ${!REGION[*]}; do [ "${REGION[$i]}" != $1 ] || printf '%s ' $i; done; }
outside_a() { local i; for i in ${!REGION[*]}; do [ "${REGION[$i]}" = A ] || printf '%s ' $i; done; }
extra_cnf() {
   case $LAYOUT in tailers|far-replica) semisync_cnf ;; esac
   case " $GROUP " in *" $1 "*)
      group_cnf $1 "$GROUP"; echo "loose-group_replication_paxos_single_leader=$SINGLE"
      # who should lead next: a server in region A, if one is left
      [ "${REGION[$1]}" != A ] || echo "loose-group_replication_member_weight=80" ;;
   esac
}
describe_layout() {
   echo "Setup:    $about."
   echo "          Regions are $RTT milliseconds apart, round trip. Servers in the same region are 1 millisecond apart."
   [ "${BREAK:-}" != near ] || echo "          BROKEN ON PURPOSE: every server is in region A."
   case $LAYOUT in tailers|far-replica) echo "          Semi-sync waits for one yes, and never gives up waiting." ;; esac
}
build_layout() {
   local i voters=2
   net_up ${!REGION[*]}
   [ $LAYOUT = alone ] || check_links
   start_servers $MYSQLS
   if [ -n "$GROUP" ]; then
      start_group $GROUP
      check "The group runs with paxos_single_leader = $SINGLE" "the setting only counts if the whole group started with it" "the group says" \
         "$(ask 1 'SELECT IF(WRITE_CONSENSUS_SINGLE_LEADER_CAPABLE, "ON", "OFF") FROM performance_schema.replication_group_communication_information')" $SINGLE
   fi
   make_table
   case $LAYOUT in
      tailers)
         q 1 -e "SET GLOBAL rpl_semi_sync_${S}_enabled=ON"
         if [ -n "${UNINVITED:-}" ]; then tell 4 "SET GLOBAL rpl_semi_sync_${R}_enabled=ON"; voters=3; fi
         follow 4 1; for i in 2 3; do start_tailer $i 1; done; for i in 5 6; do start_tailer $i 4; done ;;
      far-replica)
         q 1 -e "SET GLOBAL rpl_semi_sync_${S}_enabled=ON"
         for i in 2 3; do q $i -e "SET GLOBAL rpl_semi_sync_${R}_enabled=ON"; follow $i 1; done ;;
      group-and-copy) follow 4 1 ;;
   esac
   case $LAYOUT in tailers|far-replica)
      sleep 2; wait_for 20 has_clients 1 $voters
      check "$voters servers can say yes to the primary" "one more or one less would be another layout" "semi-sync replicas" "$(semi_clients 1)" $voters ;;
   esac
   [ $fail = 0 ] || die "the layout did not come up"
   setup_line
}
warm_up() {
   step "Start the load" "8 clients next to the primary. Each inserts one tiny row, notes that it was told OK, then pauses $PAUSE seconds."
   start_load; sleep 5
   local t; t=$(now)
   check "The clients are being told OK" "without answered writes there is nothing to lose" "commits answered in the last 3 seconds" "$([ "$(tally count $(add $t -3) $t)" -gt 0 ] && echo some || echo none)" some
}

# ---- the takeover -----------------------------------------------------------
# Group Replication does this by itself. With semi-sync it is the job of a tool or a person, so here it is a script:
#   1. reach every server that could have said yes to the old primary. If one is silent, stop
#   2. make them stop following it. From now on it can't tell anyone OK
#   3. read what they have, and take the newest
#   4. promote
# takeover ask      refuses if a server is silent
# takeover force    a person says: go on anyway
# Sets REFUSED, and NEW and WHEN once a write is accepted. NOT_STOPPED=1 leaves out step 2, on purpose.
takeover() {
   local i g silent= best= from= me=4 heard=
   REFUSED= NEW=
   [ $LAYOUT = tailers ] || me=3
   note "Who could have said yes? Servers 2 and 3. We ask from server $me, in region ${REGION[$me]}."
   for i in 2 3; do if answers $me $i; then heard="$heard $i"; else silent="$silent $i"; fi; done
   if [ -n "$silent" ] && [ $1 = ask ]; then
      note "REFUSED: no answer from:$silent. Each could have said yes to a write that nobody else has."
      REFUSED=1; return
   fi
   [ -z "$silent" ] || note "No answer from:$silent. A person says: go on anyway. This can lose writes."
   if [ -n "${NOT_STOPPED:-}" ]; then note "LEFT OUT ON PURPOSE: they aren't told to stop following the old primary"
   else for i in $heard; do note "server $i stops following the old primary"; stop_following $me $i; done; sleep 0.5; fi
   for i in $heard; do
      g=$(holds $me $i); [ -n "$g" ] || { [ $1 = force ] && continue; note "REFUSED: server $i stopped answering"; REFUSED=1; return; }
      if [ -z "$best" ] || [ "$(ask $me "SELECT GTID_SUBSET('$best', '$g')")" = 1 ]; then best=$g from=$i; fi
   done
   if [ $LAYOUT = tailers ]; then
      if [ -n "$from" ]; then
         note "tailer $from has the newest log. Replica 4 copies what it is missing from there"
         q 4 -e "STOP REPLICA; CHANGE REPLICATION SOURCE TO SOURCE_HOST='10.9.0.$from', SOURCE_PORT=33060, SOURCE_CONNECT_RETRY=1; START REPLICA" || die "replica 4 can't follow tailer $from"
         [ "$(ask 4 "SELECT WAIT_FOR_EXECUTED_GTID_SET('$best', 30)")" = 0 ] || die "replica 4 could not get the rows from tailer $from"
      else note "there is no log to ask, so replica 4 goes on with what it has received"; q 4 -e "STOP REPLICA IO_THREAD"; apply_all 4; fi
      promote 4
   else
      note "server $from has the newest log"; q $from -e "STOP REPLICA IO_THREAD"; apply_all $from; promote $from
   fi
}
answers() { reach $1 $2 $([ $LAYOUT = tailers ] && echo 3000 || echo 3306); }                        # answers FROM SERVER
stop_following() { if [ $LAYOUT = tailers ]; then on $1 curl -s -m 3 "http://10.9.0.$2:3000/stop-replica" >/dev/null; else q $2 -e "STOP REPLICA IO_THREAD"; fi; }
holds() {
   if [ $LAYOUT = tailers ]; then
      on $1 curl -s -m 3 "http://10.9.0.$2:3000/status" | python3 -c 'import json, sys; print(json.load(sys.stdin)["replica"]["position"].split("/")[-1])' 2>/dev/null
   else received $2; fi
}
promote() {   # it stops following, starts to wait for its own yes-sayers, and opens
   local i
   q $1 -e "STOP REPLICA; RESET REPLICA ALL" || die "could not promote server $1"
   case $LAYOUT in
      tailers)   # a tailer asks for semi-sync only when it connects, so server 4's own tailers have to connect again
         q 4 -e "SET GLOBAL rpl_semi_sync_${S}_enabled=ON"
         for i in 5 6; do for g in stop start; do on $i curl -s -m 5 http://127.0.0.1:3000/$g-replica >/dev/null; done; done ;;
      far-replica)
         q $1 -e "SET GLOBAL rpl_semi_sync_${S}_enabled=ON"
         for i in 2 3; do [ $i = $1 ] || ! reach $1 $i 3306 || q $i -e "STOP REPLICA; CHANGE REPLICATION SOURCE TO SOURCE_HOST='10.9.0.$1'; START REPLICA"; done ;;
   esac
   q $1 -e "SET GLOBAL super_read_only=OFF, read_only=OFF"
   note "server $1, in region ${REGION[$1]}, is open for writes"
   first_write 20 $1
}
count_lost() {   # what does the new primary lack?
   lost $NEW
   number "writes that a client was told are committed" "$ANSWERED"
   number "of those, missing on the new primary" "$LOST"
}
