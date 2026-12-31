#!/usr/bin/env bash
# The evidence for "Semi-sync 304", "When slow looks like dead": can a busy primary be thrown out of its own group?
# Usage: 23-group-expels-primary.sh old-defaults|old-5-seconds|current
#   old-defaults    MySQL 8.0.20, which expels a silent member at once and doesn't let it try to come back
#   old-5-seconds   MySQL 8.0.20 with group_replication_member_expel_timeout = 5, the default since 8.0.21
#   current         the lab's MySQL 8.4 with its own defaults
# The first two download MySQL 8.0.20 (44 megabytes) from mysql.com once, and check it.
# RUNS=3 repeats it. Takes 2 to 5 minutes a run. Needs private networks: see net-lib.sh. It doesn't use the lab's cluster.
source "$(dirname "$0")/lib.sh"
source "$LABDIR/experiments/net-lib.sh"
NEED_MB=${NEED_MB:-2000} mode=${1:-}
source "$LABDIR/experiments/servers-lib.sh"
case $mode in
   old-defaults)  title="MySQL 8.0.20 with its defaults"; OLD_MYSQL=1 ;;
   old-5-seconds) title="MySQL 8.0.20, with 5 seconds before a silent member is expelled"; OLD_MYSQL=1 ;;
   current)       title="MySQL 8.4 with its defaults" ;;
   *) die "usage: $0 old-defaults|old-5-seconds|current" ;;
esac
if [ -n "${OLD_MYSQL:-}" ] && [ -z "${INSIDE:-}" ]; then
   export MYSQL_VERSION=8.0.20
   if [ ! -x "$BINARIES/8.0.20/bin/mysqld" ]; then
      step "Download MySQL 8.0.20"
      # The checksum is of the file whose signature by MySQL Release Engineering (key 5072E1F5) we checked on 2026-12-30.
      f=mysql-8.0.20-linux-x86_64-minimal.tar.xz sum=9859d4928b35c38bed0a15470c53744ddd9d13d8fca560910ee6ea3becf51b88
      mkdir -p "$LAB/downloads" "$BINARIES"
      [ -f "$LAB/downloads/$f" ] || curl -fL --no-progress-meter -o "$LAB/downloads/$f" "https://cdn.mysql.com/archives/mysql-8.0/$f" || die "could not download $f"
      echo "$sum  $LAB/downloads/$f" | sha256sum --check --quiet || die "$LAB/downloads/$f isn't the file we checked. Delete it and try again"
      rm -rf "$BINARIES/8.0.20.part"; mkdir "$BINARIES/8.0.20.part"
      tar -xJf "$LAB/downloads/$f" -C "$BINARIES/8.0.20.part" --strip-components=1 && mv "$BINARIES/8.0.20.part" "$BINARIES/8.0.20" || die "could not unpack $f"
   fi
   bash "$LABDIR/setup.sh" --fetch >/dev/null || die "MySQL 8.0.20 can't run here. See: MYSQL_VERSION=8.0.20 bash setup.sh --fetch"
fi
private_net "$@"

LINK=2000000 ROUNDS=6
intro "Can a busy primary be thrown out of its own group? $title." <<TXT
Setup:    a group of 3 servers. Server 1 is the primary.
Load:     every 10 seconds, 4 clients each commit one transaction of 10 megabytes. $ROUNDS rounds.
Links:    each one is capped at $LINK bytes per second while that happens. Then the cap goes, and we wait a minute.
          Nothing is killed or cut. Every server is healthy the whole time.
TXT
rtt() { echo 0.2; }; SPEED=$LINK
net_up 1 2 3
step "Check that the cap is real, then take it off until the group is up"
peers_up
for i in 2 3; do
   got=$(speed_between $i 1 $((LINK * 3))); number "server 1 to $i carries" "$got" "bytes per second"
   is "$got > $LINK * 0.85 && $got < $LINK * 1.15" || die "asked for $LINK bytes per second"
done
peers_down
set_links "1 2" "2 3" speed=0

extra_cnf() {
   group_cnf $1 "1 2 3"; echo "loose-group_replication_compression_threshold=0"
   [ -z "${OLD_MYSQL:-}" ] || echo "binlog-checksum=NONE"        # Group Replication needs it before 8.0.21
   [ $mode != old-5-seconds ] || echo "loose-group_replication_member_expel_timeout=5"
}
start_servers 1 2 3
start_group 1 2 3
make_table
setup_line
note "group_replication_member_expel_timeout = $(ask 1 'SELECT @@group_replication_member_expel_timeout') seconds, group_replication_autorejoin_tries = $(ask 1 'SELECT @@group_replication_autorejoin_tries')"

step "Cap every link, and send the bursts"
set_links "1 2" "2 3" speed=$LINK
start=$(now)
( last=; while [ ! -e "$D/stop" ]; do   # what server 2 sees, when it changes
     s=$(members 2); [ "$s" = "$last" ] || { echo "   $(since $start) seconds, server 2 lists: ${s:-no answer}"; last=$s; }; sleep 1; done ) & disown
for b in $(seq $ROUNDS); do
   for c in 1 2 3 4; do
      ( for try in 1 2 3; do for m in 1 2 3; do   # the clients follow the primary, as an application would
           [ "$(quick $m 2 'SELECT @@super_read_only')" = 0 ] || continue
           big_write $((b * 10 + c)) 10 $m; exit      # if it failed, nobody knows if it happened, so it isn't sent twice
        done; sleep 1; done ) &
   done
   sleep 10
done
set_links "1 2" "2 3" speed=0
note "the bursts and the cap are over"
sleep 60; stop_load
expelled=$(grep -l 'Member was expelled from the group' "$D"/n?.err | sed 's/.*n\(.\)\.err/\1/' | tr '\n' ' ' | sed 's/ $//')
state=$(ask 1 "SELECT member_state FROM performance_schema.replication_group_members WHERE member_id=@@server_uuid")
number "large transactions answered OK, of $((ROUNDS * 4))" "$(wc -l <"$D/bigacks")"
note "servers that were expelled: ${expelled:-none}"
check "Server 1 still answers" "it was busy, and never down" "server 1 answers" "$(yesno quick 1 3 'SELECT 1')" yes
if [ $mode = old-defaults ]; then
   check "HAZARD: the group expelled its healthy primary" "it was slow to answer, and that looked like dead" "server 1 was expelled" "$(yesno grep -q 1 <<<"$expelled")" yes
   check "HAZARD: it didn't come back by itself" "somebody has to notice, and start it again" "state of server 1 a minute later" "$state" ERROR
   finish "On slow links, these defaults turn a busy primary into a failover." "Check group_replication_member_expel_timeout on older versions."
fi
check "Nobody was expelled" "5 more seconds were enough for a busy member to answer" "servers expelled" "${expelled:-none}" none
wait_for 60 has_online 1 3
check "All 3 members are still in the group" "the bursts made it slow, not smaller" "members online" "$(online 1)" 3
finish "With 5 more seconds, the same bursts expelled nobody."
