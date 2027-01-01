#!/usr/bin/env bash
# Is the failover order from post 204 safe on MariaDB? No failover tool.
#
# Usage: 34-mariadb-failover-order.sh ORDER APPLIER [VERSION]
#   ORDER    receiver-first  the order in 204: stop receiving, then apply
#            receiver-last   apply while the receiver still runs, then stop it
#            by-position     both threads are down already: replay by file
#   APPLIER  what the applier of the replica with the only copy is doing:
#            healthy         it has applied everything
#            slow            it is behind, and works
#            stopped         somebody stopped it
#            broken          it stopped on a duplicate key
#            breaks-later    it is behind, and hits the duplicate key after
#                            the receiver was stopped
#   VERSION  12.3 (default) or 10.11
#
# Starts its own three MariaDB servers, and deletes them at the end.
# It doesn't touch the MySQL sandbox.
# Exit codes: 0 every check passed, 1 a check failed or the lab broke.
# Bash and not Python, because it shares the lab's helpers.
# The strict settings come after the lab's helpers, which are older than them.
export LC_ALL=C

EXPERIMENTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly EXPERIMENTS
# shellcheck source=/dev/null
source "${EXPERIMENTS}/lib.sh"
# shellcheck source=/dev/null
source "${EXPERIMENTS}/mariadb-lib.sh"
set -eo pipefail
shopt -s inherit_errexit

readonly NEVER=4294967295 # semi-sync timeout in milliseconds, about 50 days
readonly APPLY_SECONDS=8  # how long the check in step 3 waits
readonly LAST_ROW=701     # acknowledged, and only replica 1 received it
readonly BAD_ROW=700      # the row that the applier can trip over
LOCK_PID=""

usage() {
  die "usage: $0 receiver-first|receiver-last|by-position \
healthy|slow|stopped|broken|breaks-later [12.3|10.11]"
}

# status_of NODE FIELD: one field, or "none"
status_of() {
  local value
  value="$(rstatus "$1" "$2")"
  printf '%s\n' "${value:-none}"
}

show_threads() {
  local receiving applying received applied
  receiving="$(status_of "$1" Slave_IO_Running)"
  applying="$(status_of "$1" Slave_SQL_Running)"
  received="$(status_of "$1" Gtid_IO_Pos)"
  applied="$("$1" 'SELECT @@gtid_slave_pos')"
  note "$1: receiving=${receiving}, applying=${applying},\
 received up to ${received}, applied up to ${applied}"
}

# is_status NODE FIELD VALUE
is_status() {
  local value
  value="$(status_of "$1" "$2")"
  [[ "${value}" == "$3" ]]
}

# has_semi_clients NODE COUNT
has_semi_clients() {
  local count
  count="$(status "$1" Rpl_semi_sync_master_clients)"
  [[ "${count}" == "$2" ]]
}

turn_on_semi_sync() {
  step "Turn on semi-sync: AFTER_SYNC, and never give up waiting"
  act p "SET GLOBAL rpl_semi_sync_master_wait_point=AFTER_SYNC"
  act p "SET GLOBAL rpl_semi_sync_master_timeout=${NEVER}"
  act p "SET GLOBAL rpl_semi_sync_master_enabled=ON"
  local node
  for node in r1 r2; do
    act "${node}" "SET GLOBAL rpl_semi_sync_slave_enabled=ON"
    act "${node}" "STOP REPLICA IO_THREAD; START REPLICA IO_THREAD"
  done
  wait_until 20 has_semi_clients p 2 || die "semi-sync has no 2 replicas"
}

# hold_applier: a lock on the table makes the applier wait
hold_applier() {
  r1 \
    "LOCK TABLES lab.t READ; SELECT SLEEP(600) AS held" >/dev/null 2>&1 &
  LOCK_PID=$!
  sleep 1
}

release_applier() {
  local id
  id="$(r1 "SELECT ID FROM information_schema.PROCESSLIST
            WHERE INFO LIKE '%AS held%' AND ID <> CONNECTION_ID()")"
  note "r1: the lock that held the applier up is released"
  r1 "KILL ${id}"
  wait "${LOCK_PID}" || true # the client reports that it was killed
  LOCK_PID=""
}

stray_row() {
  act r1 "SET sql_log_bin=0; INSERT INTO lab.t VALUES (${BAD_ROW})"
}

prepare_applier() {
  step "Replica 1 before the crash: its applier is ${applier}"
  case "${applier}" in
    healthy) note "nothing to do" ;;
    slow) hold_applier ;;
    stopped) act r1 "STOP REPLICA SQL_THREAD" ;;
    broken) stray_row ;;
    breaks-later)
      stray_row
      hold_applier
      ;;
    *) usage ;;
  esac
}

only_copy() {
  step "One acknowledged row, and only replica 1 receives it"
  act p "INSERT INTO lab.t VALUES (${BAD_ROW})"
  wait_until 20 has_row r2 "${BAD_ROW}" || die "r2 has no row ${BAD_ROW}"
  act r2 "STOP REPLICA IO_THREAD"
  act p "INSERT INTO lab.t VALUES (${LAST_ROW})"
  wait_until 20 received_all r1 || die "r1 did not receive the row"
  local semi_sync
  semi_sync="$(status p Rpl_semi_sync_master_status)"
  check "The client got its OK for row ${LAST_ROW}" \
    "semi-sync waited for replica 1, so this row is promised" \
    "semi-sync on the primary" "${semi_sync}" ON
  case "${applier}" in
    healthy) wait_until 20 has_row r1 "${LAST_ROW}" || die "not applied" ;;
    broken) wait_until 20 is_status r1 Slave_SQL_Running No \
      || die "the applier did not stop" ;;
    *) ;; # the others are still behind, and the next check says so
  esac
  local want=0 before
  before="$(rows r1 "${LAST_ROW}")"
  [[ "${applier}" != healthy ]] || want=1
  check "Replica 1 received it, and applied it only if it is healthy" \
    "otherwise there is nothing to lose, or nothing to compare" \
    "rows with id=${LAST_ROW} on r1" "${before}" "${want}"
  kill_mariadb p
  sleep 2
  if [[ "${order}" == by-position ]]; then
    act r1 "STOP REPLICA"
  fi
  show_threads r1
}

stop_receivers() {
  act r1 "STOP REPLICA IO_THREAD"
  act r2 "STOP REPLICA IO_THREAD"
}

# apply_received: step 3. Sets ANSWER: 0 means that everything was applied
apply_received() {
  local received
  act r1 "START REPLICA SQL_THREAD" 2>&1
  [[ -z "${LOCK_PID}" ]] || release_applier
  sleep 1
  received="$(status_of r1 Gtid_IO_Pos)"
  show_threads r1
  note "r1> SELECT MASTER_GTID_WAIT('${received}', ${APPLY_SECONDS})"
  ANSWER="$(r1 "SELECT MASTER_GTID_WAIT('${received}', ${APPLY_SECONDS})")"
  note "answer: ${ANSWER}"
}

# repair: what post 202 says to do when the applier is stuck
repair() {
  step "The check refused. Repair the applier, as in post 202"
  local number
  number="$(status_of r1 Last_SQL_Errno)"
  note "r1 stopped with error ${number} (1062 is a duplicate key)"
  act r1 "SET sql_log_bin=0; DELETE FROM lab.t WHERE id=${BAD_ROW}"
  apply_received
}

replay_by_position() {
  local file position
  file="$(status_of r1 Relay_Log_File)"
  position="$(status_of r1 Relay_Log_Pos)"
  if [[ "${applier}" == broken ]]; then
    act r1 "SET sql_log_bin=0; DELETE FROM lab.t WHERE id=${BAD_ROW}"
  fi
  act r1 "CHANGE MASTER TO RELAY_LOG_FILE='${file}',
          RELAY_LOG_POS=${position}, MASTER_USE_GTID=no"
  act r1 "START REPLICA SQL_THREAD"
  wait_until 10 has_row r1 "${LAST_ROW}" || true
  show_threads r1
}

promote() {
  step "Steps 4 to 7: promote replica 1, and open writes last"
  act r1 "STOP REPLICA"
  act r1 "RESET REPLICA ALL"
  act r1 "SET GLOBAL rpl_semi_sync_master_wait_point=AFTER_SYNC"
  act r1 "SET GLOBAL rpl_semi_sync_master_timeout=${NEVER}"
  act r1 "SET GLOBAL rpl_semi_sync_master_enabled=ON"
  act r2 "STOP REPLICA"
  local port ids
  port="$(r1 'SELECT @@port')"
  act r2 "CHANGE MASTER TO MASTER_PORT=${port}"
  act r2 "START REPLICA"
  wait_until 20 has_semi_clients r1 1 || die "r2 did not attach"
  act r1 "SET GLOBAL read_only=OFF"
  act r1 "INSERT INTO lab.t VALUES (702)"
  wait_until 20 has_row r2 702 || true
  ids="$(r2 'SELECT GROUP_CONCAT(id ORDER BY id) FROM lab.t')"
  check "The other replica has every row too" \
    "the promised row has two copies again, and so has the first new one" \
    "rows 700, 701 and 702 on r2" \
    "${ids}" 700,701,702
}

# clean_up: one server is dead already, so a kill fails. Without +e, that would
# end the clean-up, leave the other servers running and change the exit code.
clean_up() {
  set +e
  mariadb_stop
}

check_arguments() {
  case "${order}" in
    receiver-first | receiver-last | by-position) ;;
    *) usage ;;
  esac
  case "${applier}" in
    healthy | slow | stopped | broken | breaks-later) ;;
    *) usage ;;
  esac
  if [[ "${order}" == by-position ]]; then
    [[ "${applier}" == stopped || "${applier}" == broken ]] \
      || die "by-position needs an applier that is stopped or broken"
  fi
}

main() {
  order="${1:-}"
  applier="${2:-}"
  local version="${3:-12.3}"
  check_arguments
  intro "204 on MariaDB: ${order}, the applier is ${applier}" <<TXT
Question: does the row that a client was promised survive the failover?
Setup:    one MariaDB ${version} primary and two replicas, with GTID and
          semi-sync. Row ${LAST_ROW} is acknowledged by replica 1 only.
Steps:    kill the primary, then follow the steps of post 204 by hand.
TXT
  set +e # the lab's helper is older than set -e, and ends the script by itself
  mariadb_servers "${version}" p r1 r2
  trap clean_up EXIT
  set -e
  echo "   (semi-sync is turned on next)"
  turn_on_semi_sync
  prepare_applier
  only_copy

  local first="" receiver
  case "${order}" in
    receiver-first)
      step "Step 2, then 3: stop the receivers, then apply"
      stop_receivers
      show_threads r1
      apply_received
      first="${ANSWER}"
      [[ "${ANSWER}" == 0 ]] || repair
      ;;
    receiver-last)
      step "Step 3, then 2: apply first, while the receiver still runs"
      receiver="$(status_of r1 Slave_IO_Running)"
      check "The receiver is running, or trying to reconnect" \
        "with both threads down, starting one would delete the relay log" \
        "Slave_IO_Running on r1, with the primary dead" \
        "${receiver}" Connecting
      apply_received
      first="${ANSWER}"
      [[ "${ANSWER}" == 0 ]] || repair
      stop_receivers
      ;;
    by-position)
      step "Both threads are down: replay the relay log by file and position"
      replay_by_position
      ;;
    *) usage ;;
  esac

  local found server
  server="$(r1 'SELECT VERSION()')"
  found="$(rows r1 "${LAST_ROW}")"
  echo "SUMMARY order=${order} applier=${applier}" \
    "mariadb=${server} first_answer=${first:-none}" \
    "last_answer=${ANSWER:-none} row${LAST_ROW}=${found}"

  local want=1
  if [[ "${order}" == receiver-first ]]; then
    case "${applier}" in
      stopped | broken | breaks-later) want=0 ;;
      *) want=1 ;;
    esac
  fi
  if [[ "${want}" == 0 ]]; then
    check "The promised row is gone" \
      "both threads were down, so START deleted the relay log" \
      "rows with id=${LAST_ROW} on r1" "${found}" 0
    check "And the check in step 3 says that all is well" \
      "nothing warns the person who follows the steps" \
      "the last answer" "${ANSWER}" 0
    finish "On MariaDB, don't stop the receiver before the applier is done."
  fi
  check "The promised row is on replica 1" "nothing was deleted" \
    "rows with id=${LAST_ROW} on r1" "${found}" 1
  promote
  finish "The row survived, with the order ${order}."
}

main "$@"
