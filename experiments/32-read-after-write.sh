#!/usr/bin/env bash
#
# Does a replica show you a write that was just answered OK?
# The evidence for "Semi-sync 410". DELETES AND REBUILDS the sandbox at the end.
# It is long for Bash, because it shares lib.sh with the other experiments.
#
# Usage: 32-read-after-write.sh stale|wait|other-writer|cut-off
#   stale         read on a replica right after the write
#   wait          the same, but the replica first waits for the write's GTID
#   other-writer  wait for your own GTID while somebody else has written later,
#                 then for everything that the primary has
#   cut-off       the replica loses its link to the primary before the write
#
# To prove that the checks can fail:
#   DELAY=0 in the stale mode  r2 applies at once. The default is 10 seconds
#   CUT=no in the cut-off mode the link stays up
#
# Exit codes: 0 every check passed, 1 a check failed or the run stopped.

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
set -euo pipefail
shopt -s inherit_errexit
export LC_ALL=C

readonly LINK_PORT=4440
readonly WAIT_LIMIT=5    # seconds, for a wait that is meant to run out
readonly LONG_WAIT=60    # seconds, for a wait that is meant to succeed
readonly OTHER_WRITER=5  # seconds between client A's write and client B's
readonly TOLERANCE=2     # seconds that the delay may be shorter than asked
readonly CLOCK_SLACK=100 # milliseconds
readonly DELAY=${DELAY:-10}
readonly CUT=${CUT:-yes}

relay=''    # process id of the relay, while it runs
answered='' # insert: was the client told OK?
gtid=''     # insert: the GTID of that write
waited=''   # wait_and_read: 0 the write is there, 1 the time ran out
found=''    # wait_and_read: the ids of the rows, or none
took=''     # wait_and_read: milliseconds
answer=''   # ask_yes_no: yes or no

usage() {
  die "usage: $0 stale|wait|other-writer|cut-off"
}

# Stop unless a command succeeds in time.
#   $1  seconds   $2  what to say if it doesn't   the rest: the command
require() {
  local limit=$1
  local message=$2
  shift 2

  # Only its answer matters here, and it checks each step itself.
  # shellcheck disable=SC2310
  if ! wait_until "${limit}" "$@"; then
    die "${message}"
  fi
}

# Set $answer to yes or no: does this command succeed?
ask_yes_no() {
  answer=no
  if "$@" >/dev/null 2>&1; then
    answer=yes
  fi
}

at_least() {
  (($1 >= $2))
}

port_is_free() {
  ! (exec 3<>"/dev/tcp/127.0.0.1/${LINK_PORT}") 2>/dev/null
}

r2_has_everything() {
  local set
  local subset

  set=$(gtids p)
  subset=$(r2 "SELECT GTID_SUBSET('${set}', @@global.gtid_executed)")
  [[ ${subset} == 1 ]]
}

# Is it in r2's relay log, applied or not?
#   $1  GTID
r2_received() {
  local subset

  subset=$(r2 "SELECT GTID_SUBSET('$1', RECEIVED_TRANSACTION_SET)
    FROM performance_schema.replication_connection_status
    WHERE CHANNEL_NAME=''")
  [[ ${subset} == 1 ]]
}

start_relay() {
  local port

  require 1 "something else is listening on port ${LINK_PORT}" port_is_free
  port=$(p 'SELECT @@port')
  python3 "${LABDIR}/delay.py" "${LINK_PORT}" "${port}" 0 &
  relay=$!
  sleep 1
  require 1 "the relay did not start" kill -0 "${relay}"
}

stop_relay() {
  if [[ -n ${relay} ]]; then
    kill "${relay}" 2>/dev/null || true
    wait "${relay}" 2>/dev/null || true # it reports the signal
    relay=''
  fi
}

cleanup() {
  stop_relay
  rebuild
}

# Commit one row on the primary. Nobody else may write meanwhile.
# Sets $answered and $gtid.
#   $1  id of the row
insert() {
  local before

  before=$(gtids p)
  ask_yes_no p "INSERT INTO lab.t VALUES ($1)"
  answered=${answer}
  gtid=$(p "SELECT GTID_SUBTRACT(@@global.gtid_executed, '${before}')")
  note "p> INSERT INTO lab.t VALUES ($1)" \
    "the client was told OK: ${answered}. The write's GTID: ${gtid}"
}

# Wait on r2, then read in the same session. The read runs whatever the wait
# returned, as it does in a client that doesn't look.
# Sets $waited, $found and $took.
#   $1  GTIDs   $2  time limit in seconds   $3  ids to look for, with commas
wait_and_read() {
  local wait_sql="SELECT WAIT_FOR_EXECUTED_GTID_SET('$1', $2)"
  local read_sql="SELECT id FROM lab.t WHERE id IN ($3)"
  local ids_sql="COALESCE(GROUP_CONCAT(id ORDER BY id), 'none')"
  local start
  local end
  local output
  local -a lines

  note "r2> ${wait_sql};" "r2> ${read_sql}"
  start=$(date +%s%3N)
  output=$(r2 "${wait_sql}; ${read_sql/id/${ids_sql}}")
  end=$(date +%s%3N)
  mapfile -t lines <<<"${output}"
  waited=${lines[0]}
  found=${lines[1]}
  took=$((end - start))
  note "the wait returned ${waited}. Rows found: ${found}." \
    "Together they took ${took} milliseconds"
}

delay_r2() {
  step "Make r2 apply ${DELAY} seconds late"
  act r2 "STOP REPLICA SQL_THREAD;
      CHANGE REPLICATION SOURCE TO SOURCE_DELAY=${DELAY};
      START REPLICA SQL_THREAD"
  require "${LONG_WAIT}" "r2 did not catch up" r2_has_everything
}

check_answered() {
  check "The client was told OK" "$1" "INSERT answered" "${answered}" yes
}

run_stale() {
  local seen
  local on_primary
  local later

  delay_r2
  step "Write on the primary, then read on r2 at once"
  insert 10
  seen=$(rows r2 10)
  on_primary=$(rows p 10)
  ask_yes_no wait_until "${WAIT_LIMIT}" r2_received "${gtid}"
  check_answered "the write is committed, so a reader may expect to see it"
  check "The primary shows the row" \
    "so the row exists, and only r2 is behind" \
    "rows with id=10 on p" "${on_primary}" 1
  check "r2 has received the write" \
    "semi-sync did its job: a second server has it" \
    "GTID in r2's received set" "${answer}" yes
  check "r2 doesn't show it" \
    "this is the stale read. There is no error, only a missing row" \
    "rows with id=10 on r2" "${seen}" 0
  ask_yes_no wait_until $((DELAY + LONG_WAIT)) has_row r2 10
  later=$(rows r2 10)
  check "The row turns up later" \
    "nothing was lost. The read was only too early" \
    "rows with id=10 on r2" "${later}" 1
  finish \
    "Semi-sync promises that a second server HAS your write," \
    "not that the server SHOWS it." \
    "A read on a replica right after the OK can miss your own row."
}

run_wait() {
  local least=$((DELAY - TOLERANCE))

  delay_r2
  step "Write on the primary. r2 waits for that write, then reads"
  insert 20
  wait_and_read "${gtid}" $((DELAY + LONG_WAIT)) 20
  check_answered "the write is committed"
  check "The wait succeeded" \
    "0 means r2 has applied the write, 1 would mean that time ran out" \
    "WAIT_FOR_EXECUTED_GTID_SET" "${waited}" 0
  check "The read finds the row" \
    "you read your own write, on a replica" \
    "rows found on r2" "${found}" 20
  ask_yes_no at_least "${took}" $((least * 1000))
  check "The reader paid for it with time" \
    "the wait doesn't make r2 faster. It holds the read until r2 is ready" \
    "took at least ${least} seconds" "${answer}" yes
  finish \
    "Waiting for the GTID of your own write turns a stale read into a" \
    "slower, correct one." \
    "SUMMARY delay=${DELAY} seconds, wait and read ${took} milliseconds"
}

run_other_writer() {
  local mine
  local everything

  delay_r2
  step "Client A writes row 30. ${OTHER_WRITER} seconds later, B writes row 31"
  insert 30
  mine=${gtid}
  sleep "${OTHER_WRITER}"
  insert 31
  step "Client A reads on r2, after waiting for its OWN write"
  wait_and_read "${mine}" $((DELAY + LONG_WAIT)) 30,31
  check "A sees its own row, and not B's" \
    "B was told OK before A read, so this read is still stale" \
    "wait result, rows" "${waited}, ${found}" "0, 30"
  step "Client A asks the primary what it has, and waits for all of it"
  everything=$(gtids p)
  wait_and_read "${everything}" $((DELAY + LONG_WAIT)) 30,31
  check "A sees both rows" \
    "it has every write from before A asked, for a trip to the primary" \
    "wait result, rows" "${waited}, ${found}" "0, 30,31"
  finish \
    "Your own GTID gives you your own writes." \
    "To see everybody's, you have to ask the primary first." \
    "If you can't reach the primary, you can't ask."
}

put_relay_before_r2() {
  step "Put a relay between the primary and r2"
  start_relay
  act r2 "STOP REPLICA;
      CHANGE REPLICATION SOURCE TO SOURCE_PORT=${LINK_PORT};
      START REPLICA"
  require "${LONG_WAIT}" "r2 did not reconnect" two_replicas
  insert 1
  wait_and_read "${gtid}" "${LONG_WAIT}" 1
  check "Before the cut, the wait works through the relay" \
    "otherwise a later timeout would prove nothing" \
    "wait result, rows" "${waited}, ${found}" "0, 1"
}

run_cut_off() {
  put_relay_before_r2
  step "Cut r2 off, then write on the primary"
  if [[ ${CUT} == yes ]]; then
    stop_relay
    note "the relay is stopped"
  else
    note "CUT=${CUT}: the relay stays up"
  fi
  sleep 2
  insert 40
  check_answered "r1 still acknowledges, so the primary carries on without r2"
  step "Read on r2, waiting for the write for at most ${WAIT_LIMIT} seconds"
  wait_and_read "${gtid}" "${WAIT_LIMIT}" 40
  check "The wait ran out of time" \
    "1 is a result, not an error, so a client has to look at it" \
    "WAIT_FOR_EXECUTED_GTID_SET" "${waited}" 1
  ask_yes_no at_least "${took}" $((WAIT_LIMIT * 1000 - CLOCK_SLACK))
  check "It waited for the whole time limit" \
    "without a limit, this read would hang for as long as the cut lasts" \
    "took at least ${WAIT_LIMIT} seconds" "${answer}" yes
  check "Reading anyway gives a stale answer" \
    "the choice during a cut: no answer, or one that can be wrong" \
    "rows found on r2" "${found}" none
  step "Repair the link"
  if [[ ${CUT} == yes ]]; then
    start_relay
    act r2 "STOP REPLICA IO_THREAD; START REPLICA IO_THREAD"
  fi
  wait_and_read "${gtid}" "${LONG_WAIT}" 40
  check "The same wait now succeeds" \
    "the cut was the only thing in its way" \
    "wait result, rows" "${waited}, ${found}" "0, 40"
  finish \
    "When the replica is cut off, no function can fetch the write." \
    "You choose: return an error, or a read that can be stale." \
    "Always give the wait a time limit, and look at what it returns."
}

main() {
  local late="r2 applies every write ${DELAY} seconds late (SOURCE_DELAY),"
  local setup="${late} but RECEIVES it at once."
  local title
  local run

  [[ $# -eq 1 ]] || usage
  [[ ${DELAY} =~ ^(0|[1-9][0-9]{0,2})$ ]] \
    || die "DELAY must be a whole number of seconds, up to 999"
  case $1 in
    stale)
      title="Can you read your own write on a replica?"
      run=run_stale
      ;;
    wait)
      title="Does waiting for the write's GTID fix the stale read?"
      run=run_wait
      ;;
    other-writer)
      title="Whose writes do you see after the wait?"
      run=run_other_writer
      ;;
    cut-off)
      title="What does the wait do when the replica is cut off?"
      setup="r2 reads through a relay on port ${LINK_PORT}. r1 doesn't.
          Stopping the relay cuts r2 off, and both ends notice at once."
      run=run_cut_off
      ;;
    *) usage ;;
  esac

  intro "${title}" <<TXT
Setup:    1 primary (p) and 2 replicas (r1, r2) on one machine, with GTIDs.
          Semi-sync is lossless: a commit is answered OK once ONE replica has
          received it.
          ${setup}
Steps:    write on the primary, then read on r2.
TXT
  preflight
  trap cleanup EXIT
  require "${LONG_WAIT}" "r2 is behind before the test" r2_has_everything
  "${run}"
}

main "$@"
