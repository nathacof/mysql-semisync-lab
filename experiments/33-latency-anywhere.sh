#!/usr/bin/env bash
#
# Does the brake work wherever the wait comes from?
# The evidence for Little's Law in "Semi-sync 303": statements in progress =
# statements per second x seconds per statement.
# DELETES AND REBUILDS the sandbox at the end.
# It is long for Bash, because it shares lib.sh with the other experiments.
#
# Usage: 33-latency-anywhere.sh MODE
#   far           the replicas are 20 milliseconds away
#   narrow        the links to the replicas are full
#   primary-disk  every flush on the primary takes longer. Needs strace
#   replica-disk  the replicas flush before they answer, and each flush takes
#                 longer. Needs strace
#   hot-row       every client changes the same row, replicas far away
#   applier       the replicas receive, but don't apply. Nobody waits for that
#   wrong-place   slow disk, semi-sync off, full links: slowed, and still lost
#   arrivals      clients that arrive without waiting for each other
#
# To prove that the checks can fail:
#   DELAY=none        add no delay. Every mode with a delay must fail
#   SEMISYNC=off      in the far mode: nobody waits for the replicas
#   HALF_WINDOW=yes   count the work of half the time. The law must fail
#
# Exit codes: 0 every check passed, 1 a check failed or the run stopped.

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
set -euo pipefail
shopt -s inherit_errexit
export LC_ALL=C

readonly DELAY=${DELAY:-normal}
readonly SEMISYNC=${SEMISYNC:-on}
readonly HALF_WINDOW=${HALF_WINDOW:-no}

readonly FEW=4
readonly MANY=16
readonly SAMPLES=200         # of the sessions, one every 0.1 seconds
readonly BASE_SAMPLES=80     # a shorter look at the server without the delay
readonly WARM_UP=5           # seconds of load before measuring
readonly LONG_WAIT=300       # seconds
readonly LAW_TOLERANCE=10    # percent
readonly CEILING_SLACK=10    # percent
readonly ROUND_TRIP=20       # milliseconds
readonly LINK_BYTES=2000000  # per second
readonly BIG_ROW=100000      # bytes
readonly PRIMARY_FLUSH=10000 # microseconds
readonly REPLICA_FLUSH=4000  # microseconds
readonly WRONG_FLUSH=50000   # microseconds
readonly EVENTS=5            # relay log flushes for a one-row insert
readonly LINK_PORT=4440      # r1's. r2 takes the next one
readonly ARRIVALS=40         # new clients a second
readonly ARRIVAL_SECONDS=15
readonly MAX_CONNECTIONS=100

relays=()    # process ids of the two links
load=''      # process id of the load, while it runs
work=''      # folder for temporary files
statement='' # what every client sends, over and over
pattern=''   # matches that statement in the server's own tables
counter=''   # query that counts the finished statements

usage() {
  echo "usage: $0 far|narrow|primary-disk|replica-disk|hot-row|applier" >&2
  echo "       |wrong-place|arrivals" >&2
  exit 2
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

# Print yes or no: is this expression true? Decimals are fine.
#   $1  an awk expression. It may span lines, which awk itself doesn't allow
holds() {
  local expression=${1//$'\n'/ }

  awk "BEGIN { print (${expression}) ? \"yes\" : \"no\" }"
}

# --- load --------------------------------------------------------------------

use_small_rows() {
  statement="INSERT INTO lab.work (payload) VALUES ('x')"
  pattern="INSERT INTO%work%"
  counter="SELECT COUNT(*) FROM lab.work"
}

use_big_rows() {
  statement="INSERT INTO lab.work (payload) VALUES (REPEAT('x', ${BIG_ROW}))"
  pattern="INSERT INTO%work%"
  counter="SELECT COUNT(*) FROM lab.work"
}

use_one_row() {
  statement="UPDATE lab.hot SET hits = hits + 1 WHERE id = 1"
  pattern="UPDATE%hot%"
  counter="SELECT hits FROM lab.hot"
}

# Clients that wait: each sends its next statement after the last one's OK.
# They keep their connections open, so a new connection costs nothing here.
#   $1  how many clients
start_load() {
  (
    # It sets the paths that the MySQL programs need.
    set +u
    # shellcheck source=/dev/null
    source "${sb}/primary/sb_include" >/dev/null
    # shellcheck disable=SC2154 # sb_include sets it
    export LD_LIBRARY_PATH=${CLIENT_LD_LIBRARY_PATH}
    # shellcheck disable=SC2154 # and this one
    exec "${CLIENT_BASEDIR}/bin/mysqlslap" \
      --defaults-file="${sb}/primary/my.sandbox.cnf" --user=root \
      --create-schema=lab --no-drop --delimiter=';' \
      --concurrency="$1" --number-of-queries=100000000 \
      --query="${statement}" >/dev/null
  ) &
  load=$!
}

nobody_works() {
  local busy

  busy=$(p "SELECT COUNT(*) FROM performance_schema.processlist
    WHERE COMMAND = 'Query' AND INFO LIKE '${pattern}'
      AND ID <> CONNECTION_ID()")
  [[ ${busy} == 0 ]]
}

stop_load() {
  if [[ -n ${load} ]]; then
    kill "${load}" 2>/dev/null || true
    wait "${load}" 2>/dev/null || true # it reports the signal
    load=''
  fi
}

# --- measuring ---------------------------------------------------------------

snapshot_sql() {
  echo "SELECT 'snapshot', UNIX_TIMESTAMP(SYSDATE(6)), (${counter}),
    COALESCE(SUM(COUNT_STAR), 0), COALESCE(SUM(SUM_TIMER_WAIT), 0) / 1e12
    FROM performance_schema.events_statements_summary_by_digest
    WHERE DIGEST_TEXT LIKE '${pattern}';"
}

# Measure the running load. Three separate sources, because working one number
# out from another would make the law true whatever the server does:
#   in_progress  sessions running the statement, counted in the process list
#   rate         finished statements, counted in the table
#   seconds      time per statement, from the server's own statement timer
# Sets those three, and $most (the highest count of sessions).
#   $1  number of samples
measure() {
  local i

  {
    snapshot_sql
    for ((i = 0; i < $1; i++)); do
      echo "SELECT 'sample', COUNT(*) FROM performance_schema.processlist
        WHERE COMMAND = 'Query' AND INFO LIKE '${pattern}'
          AND ID <> CONNECTION_ID();
        DO SLEEP(0.1);"
    done
    snapshot_sql
  } >"${work}/measure.sql"
  "${sb}/p" -u root -BN <"${work}/measure.sql" >"${work}/measure.out"
  summarize >"${work}/summary"
  read -r in_progress rate seconds most <"${work}/summary"
  note "in progress ${in_progress} (most: ${most}), ${rate} per second," \
    "${seconds} seconds each"
}

summarize() {
  awk -v half="${HALF_WINDOW}" '
    $1 == "sample" { total += $2; n++; if ($2 > most) most = $2 }
    $1 == "snapshot" && !t0 { t0 = $2; c0 = $3; q0 = $4; w0 = $5; next }
    $1 == "snapshot" { t = $2 - t0; c = $3 - c0; q = $4 - q0; w = $5 - w0 }
    END {
      if (half == "yes") c /= 2
      printf "%.2f %.1f %.5f %d\n", total / n, c / t, q ? w / q : 0, most
    }' "${work}/measure.out"
}

# Measure once with this many clients, then let everything settle.
#   $1  clients   $2  samples
run_load() {
  start_load "$1"
  sleep "${WARM_UP}"
  require 1 "the load stopped, and mysqlslap says why above" \
    kill -0 "${load}"
  measure "$2"
  stop_load
  require "${LONG_WAIT}" "statements are still waiting" nobody_works
}

replicas_caught_up() {
  local all
  local node
  local done_by_node

  all=$(gtids p)
  for node in r1 r2; do
    done_by_node=$("${node}" \
      "SELECT GTID_SUBSET('${all}', @@global.gtid_executed)")
    [[ ${done_by_node} == 1 ]] || return 1
  done
}

empty_tables() {
  p "TRUNCATE TABLE lab.work; UPDATE lab.hot SET hits = 0"
}

measure_baseline() {
  step "Before: ${MANY} clients, nothing added"
  run_load "${MANY}" "${BASE_SAMPLES}"
  base_rate=${rate}
  require "${LONG_WAIT}" "the replicas are behind" replicas_caught_up
  empty_tables
}

# --- where the wait comes from -----------------------------------------------

port_is_free() {
  ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

# Send both replicas through a link.
#   $1  round trip in milliseconds   $2  bytes per second, 0 for no limit
add_links() {
  local delay=$1
  local cap=$2
  local port=${LINK_PORT}
  local primary_port
  local node

  if [[ ${DELAY} == none ]]; then
    delay=0
    cap=0
  fi
  note "both replicas: round trip ${delay} milliseconds," \
    "limit ${cap} bytes per second (0 = none)"
  primary_port=$(p 'SELECT @@port')
  for node in r1 r2; do
    require 1 "something else is listening on port ${port}" \
      port_is_free "${port}"
    python3 "${LABDIR}/delay.py" "${port}" "${primary_port}" \
      "${delay}" "${cap}" &
    relays+=("$!")
    sleep 1
    "${node}" "STOP REPLICA;
      CHANGE REPLICATION SOURCE TO SOURCE_PORT=${port};
      START REPLICA"
    port=$((port + 1))
  done
  require "${LONG_WAIT}" "the replicas did not reconnect" both_receive
  # commits sent right after a reconnect stall for about a second
  sleep "${WARM_UP}"
}

both_receive() {
  local connected

  connected=$(p "SELECT COUNT(*) FROM performance_schema.processlist
    WHERE COMMAND LIKE 'Binlog Dump%'")
  [[ ${connected} == 2 ]]
}

cut_links() {
  local pid

  for pid in "${relays[@]}"; do
    kill "${pid}" 2>/dev/null || true
    wait "${pid}" 2>/dev/null || true # it reports the signal
  done
  relays=()
}

answers() {
  "$1" "SELECT 1" >/dev/null 2>&1
}

# Restart a server so that each flush to disk is held for a while.
# A delay of 1 microsecond keeps strace itself in the baseline.
#   $1  folder in the sandbox   $2  its client: p, r1 or r2
#   $3  microseconds
restart_with_slow_disk() {
  local folder="${sb}/$1"

  "${folder}/stop" >/dev/null
  (
    # It sets the paths that the MySQL programs need.
    set +u
    # shellcheck source=/dev/null
    source "${folder}/sb_include" >/dev/null
    # shellcheck disable=SC2154 # sb_include sets it
    cd "${BASEDIR}"
    exec strace -f --seccomp-bpf -qq -o /dev/null \
      -e trace=fsync,fdatasync \
      -e inject="fsync,fdatasync:delay_enter=$3" \
      "${BASEDIR}/bin/mysqld" --defaults-file="${folder}/my.sandbox.cnf" \
      >"${work}/$1.out" 2>&1
  ) &
  disown # or Bash reports it as killed when the sandbox is rebuilt
  require "${LONG_WAIT}" "$1 did not start under strace" answers "$2"
  note "$1: each flush is held for at least $3 microseconds"
}

# Set the delay on the primary's disk, or on the replicas' disks.
#   $1  primary or replicas   $2  microseconds
slow_disk() {
  local delay=$2
  local node

  if [[ ${DELAY} == none ]]; then
    delay=1
  fi
  if [[ $1 == primary ]]; then
    restart_with_slow_disk primary p "${delay}"
    # otherwise they try again only after a minute
    for node in r1 r2; do
      "${node}" "STOP REPLICA IO_THREAD; START REPLICA IO_THREAD"
    done
  else
    restart_with_slow_disk node1 r1 "${delay}"
    restart_with_slow_disk node2 r2 "${delay}"
  fi
  settings
  require "${LONG_WAIT}" "the replicas did not reconnect" both_receive
  sleep "${WARM_UP}"
}

# A restart forgets these, so set them again after each one.
settings() {
  local node
  local enabled=1

  if [[ ${SEMISYNC} == off || ${mode} == wrong-place ]]; then
    enabled=0
  fi
  p "SET GLOBAL rpl_semi_sync_source_enabled=${enabled}"
  for node in r1 r2; do
    "${node}" "SET GLOBAL sync_relay_log=${sync_relay_log}"
  done
}

# --- checks ------------------------------------------------------------------

# in_progress = rate x seconds, within the tolerance
check_law() {
  local product
  local answer

  product=$(awk "BEGIN { printf \"%.2f\", ${rate} * ${seconds} }")
  answer=$(holds "${in_progress} > 0 &&
    (${product} - ${in_progress}) ^ 2 <=
    (${in_progress} * ${LAW_TOLERANCE} / 100) ^ 2")
  check "Little's Law holds with $1 clients" \
    "${rate} per second x ${seconds} seconds = ${product} in progress" \
    "${product} is within ${LAW_TOLERANCE}% of the ${in_progress} counted" \
    "${answer}" yes
}

check_limit() {
  local answer

  answer=$(holds "${most} <= $1")
  check "Never more than $1 statements in progress" \
    "a client that waits for its OK can't send another" \
    "the most seen was ${most}, no more than $1" "${answer}" yes
}

check_ceiling() {
  local answer

  answer=$(holds "${rate} <= $1 * (1 + ${CEILING_SLACK} / 100)")
  check "The added wait sets the pace" \
    "worked out before the run: at most $1 per second" \
    "${rate} per second is no more than $1, plus ${CEILING_SLACK}%" \
    "${answer}" yes
}

# The two runs with a delay, and everything they have in common.
#   $1  most statements per second with FEW clients   $2  with MANY
#   $3  delay (clients share the wait) or bottleneck (they queue for it)
measure_slowed() {
  local few_rate
  local answer

  step "After: ${FEW} clients"
  run_load "${FEW}" "${SAMPLES}"
  check_law "${FEW}"
  check_limit "${FEW}"
  check_ceiling "$1"
  few_rate=${rate}

  step "After: ${MANY} clients"
  run_load "${MANY}" "${SAMPLES}"
  check_law "${MANY}"
  check_limit "${MANY}"
  check_ceiling "$2"

  answer=$(holds "${rate} <= ${base_rate} / 2")
  check "The clients slowed down, and nobody told them to" \
    "each waits for its OK, so a longer wait means fewer statements" \
    "${rate} per second is at most half of the ${base_rate} before" \
    "${answer}" yes
  if [[ $3 == delay ]]; then
    answer=$(holds "${rate} >= 2 * ${few_rate}")
    check "More clients get more done" \
      "they wait at the same time, so a delay can be shared" \
      "${rate} per second is at least twice the ${few_rate} of ${FEW} clients" \
      "${answer}" yes
  else
    answer=$(holds "${rate} <= 1.3 * ${few_rate}")
    check "More clients only wait longer" \
      "they stand in one line, and it moves no faster" \
      "${rate} per second is at most 1.3 times the ${few_rate}" \
      "${answer}" yes
  fi
  summary="SUMMARY ${mode}: before ${base_rate} per second. ${FEW} clients:"
  summary+=" ${few_rate}. ${MANY} clients: ${rate} per second x ${seconds}"
  summary+=" seconds, ${in_progress} in progress"
}

finish_slowed() {
  finish "$1" \
    "The clients slowed down by themselves, because each one waits." \
    "${summary}"
}

# --- the modes ---------------------------------------------------------------

run_far() {
  local per_client=$((1000 / ROUND_TRIP))

  use_small_rows
  measure_baseline
  step "Move both replicas ${ROUND_TRIP} milliseconds away"
  add_links "${ROUND_TRIP}" 0
  measure_slowed $((FEW * per_client)) $((MANY * per_client)) delay
  finish_slowed "The wait was distance."
}

run_narrow() {
  local most_rows=$((LINK_BYTES / BIG_ROW))

  use_big_rows
  measure_baseline
  step "Make both links narrow, with rows of ${BIG_ROW} bytes"
  add_links 0 "${LINK_BYTES}"
  measure_slowed "${most_rows}" "${most_rows}" bottleneck
  finish_slowed "The wait was a full link."
}

run_primary_disk() {
  # one flush for the redo log, then one for the binary log
  local per_client=$((1000000 / (2 * PRIMARY_FLUSH)))

  use_small_rows
  slow_disk primary 1
  measure_baseline
  step "Make the primary's disk slow"
  slow_disk primary "${PRIMARY_FLUSH}"
  measure_slowed $((FEW * per_client)) $((MANY * per_client)) delay
  finish_slowed "The wait was the primary's own disk."
}

run_replica_disk() {
  local most_commits=$((1000000 / (EVENTS * REPLICA_FLUSH)))

  # Before: as in every mode, the replicas answer without flushing. With
  # flushing on, a real disk can be the bottleneck already.
  use_small_rows
  slow_disk replicas 1
  measure_baseline
  step "Make the replicas flush before they answer, to slow disks"
  if [[ ${DELAY} == normal ]]; then
    sync_relay_log=1
  fi
  slow_disk replicas "${REPLICA_FLUSH}"
  measure_slowed "${most_commits}" "${most_commits}" bottleneck
  finish_slowed "The wait was the disks of other servers."
}

run_hot_row() {
  local most_commits=$((1000 / ROUND_TRIP))

  use_one_row
  measure_baseline
  step "Move both replicas ${ROUND_TRIP} milliseconds away"
  note "the row stays locked until a replica has answered"
  add_links "${ROUND_TRIP}" 0
  measure_slowed "${most_commits}" "${most_commits}" bottleneck
  finish_slowed "The wait was a row lock, held for a round trip."
}

run_applier() {
  local before
  local after
  local answer

  use_small_rows
  measure_baseline
  step "Stop both appliers"
  act r1 "STOP REPLICA SQL_THREAD"
  act r2 "STOP REPLICA SQL_THREAD"
  before=$(r1 "${counter}")
  step "After: ${MANY} clients"
  run_load "${MANY}" "${SAMPLES}"
  after=$(r1 "${counter}")
  check_law "${MANY}"
  answer=$(holds "${rate} >= 0.7 * ${base_rate}")
  check "Nobody slowed down" \
    "the primary doesn't wait for a replica to apply, so there is no brake" \
    "${rate} per second is at least 70% of the ${base_rate} before" \
    "${answer}" yes
  check "The replica shows none of the work" \
    "the backlog grew all along, and no client could tell" \
    "new rows on r1" "$((after - before))" 0
  act r1 "START REPLICA SQL_THREAD"
  act r2 "START REPLICA SQL_THREAD"
  finish "The brake only feels a wait that the client waits for." \
    "SUMMARY applier: before ${base_rate}, after ${rate} per second"
}

run_wrong_place() {
  local per_client=$((1000000 / (2 * WRONG_FLUSH)))
  local most_rows=$((LINK_BYTES / BIG_ROW))
  local committed
  local held
  local missing
  local answer

  use_big_rows
  slow_disk primary 1
  measure_baseline
  step "Make the primary's disk slow and the links narrow. Semi-sync is off"
  slow_disk primary "${WRONG_FLUSH}"
  add_links 0 "${LINK_BYTES}"
  step "After: ${MANY} clients, then cut both links"
  start_load "${MANY}"
  sleep "${WARM_UP}"
  measure "${SAMPLES}"
  committed=$(p "${counter}")
  cut_links
  stop_load
  check_law "${MANY}"
  check_limit "${MANY}"
  check_ceiling $((MANY * per_client))
  answer=$(holds "${rate} <= ${base_rate} / 2")
  check "The clients slowed down" \
    "the disk is a brake too" \
    "${rate} per second is at most half of the ${base_rate} before" \
    "${answer}" yes

  step "Let the replicas apply everything they received"
  held=$(most_held)
  missing=$((committed - held))
  note "committed before the cut: ${committed}, on a replica: ${held}"
  answer=$(holds "${missing} > ${MANY}")
  check "Rows are lost with the primary all the same" \
    "the disk's pace has nothing to do with the link's ${most_rows} rows" \
    "${missing} rows on neither replica, more than the ${MANY} unanswered" \
    "${answer}" yes
  summary="SUMMARY wrong-place: before ${base_rate}, after ${rate} per second,"
  summary+=" ${missing} of ${committed} rows lost"
  finish "Any wait slows the clients down." \
    "Only the wait for a replica makes the OK true." \
    "${summary}"
}

# The rows on the replica that has the most.
most_held() {
  local node
  local received
  local rows
  local best=0

  for node in r1 r2; do
    "${node}" "STOP REPLICA IO_THREAD"
    received=$("${node}" "SELECT RECEIVED_TRANSACTION_SET
      FROM performance_schema.replication_connection_status
      WHERE CHANNEL_NAME = ''")
    received=${received//\\n/}
    "${node}" "SELECT WAIT_FOR_EXECUTED_GTID_SET('${received}',
      ${LONG_WAIT})" >/dev/null
    rows=$("${node}" "${counter}")
    if ((rows > best)); then
      best=${rows}
    fi
  done
  echo "${best}"
}

# Clients that don't wait for each other: a new one arrives all the time.
arrive() {
  local i
  local pids=()
  local gap

  gap=$(awk "BEGIN { print 1 / ${ARRIVALS} }")
  for ((i = 0; i < ARRIVALS * ARRIVAL_SECONDS; i++)); do
    "${sb}/p" -u root -e "${statement}" >/dev/null 2>>"${work}/refused" &
    pids+=("$!")
    sleep "${gap}"
  done
  for i in "${pids[@]}"; do
    wait "${i}" || true # the refused ones are counted from their messages
  done
}

run_arrivals() {
  local refused
  local answer
  local near_limit=$((MAX_CONNECTIONS * 95 / 100))

  use_big_rows
  step "Make both links narrow, with rows of ${BIG_ROW} bytes"
  add_links 0 "${LINK_BYTES}"
  act p "SET GLOBAL max_connections=${MAX_CONNECTIONS}"
  step "${ARRIVALS} new clients a second, whether or not the others are done"
  : >"${work}/refused"
  arrive &
  load=$!
  measure $((ARRIVAL_SECONDS * 9))
  wait "${load}" || true
  load=''
  refused=$(grep -c 'Too many connections' "${work}/refused" || true)
  note "refused with 'Too many connections': ${refused}"
  answer=$(holds "${most} > ${MANY}")
  check "Nothing holds the number in progress down" \
    "these clients don't wait, so a slower server only collects more of them" \
    "the most seen was ${most}, above ${MANY}" "${answer}" yes
  answer=$(holds "${most} >= ${near_limit}")
  check "The line grows to the connection limit" \
    "the limit is the only brake left" \
    "the most seen was ${most}, at least ${near_limit} of ${MAX_CONNECTIONS}" \
    "${answer}" yes
  answer=$(holds "${refused} > 0")
  check "Then clients are turned away" \
    "the limit protects the server by refusing work" \
    "${refused} refused, more than 0" "${answer}" yes
  finish "The brake needs callers that wait." \
    "Without them, set a connection limit." \
    "SUMMARY arrivals: most in progress ${most}, refused ${refused}"
}

# --- start and end -----------------------------------------------------------

cleanup() {
  stop_load
  # a commit that waits for a replica would hold up the shutdown
  "${sb}/p" -u root -e "SET GLOBAL rpl_semi_sync_source_enabled=0" \
    2>/dev/null || true
  cut_links
  rm -rf -- "${work:?}"
  rebuild
}

main() {
  local title
  local run

  [[ $# -eq 1 ]] || usage
  mode=$1
  sync_relay_log=10000
  case ${mode} in
    far) title="The replicas are far away" run=run_far ;;
    narrow) title="The links are full" run=run_narrow ;;
    primary-disk) title="The primary's disk is slow" run=run_primary_disk ;;
    replica-disk) title="The replicas' disks are slow" run=run_replica_disk ;;
    hot-row) title="Every client wants the same row" run=run_hot_row ;;
    applier) title="The replicas can't keep up" run=run_applier ;;
    wrong-place) title="A brake in the wrong place" run=run_wrong_place ;;
    arrivals) title="Clients that don't wait" run=run_arrivals ;;
    *) usage ;;
  esac
  case ${mode} in
    primary-disk | replica-disk | wrong-place)
      command -v strace >/dev/null || die "strace is missing: install it first"
      ;;
    *) ;;
  esac

  intro "${title}: does the brake still work?" <<TXT
Setup:    1 primary (p) and 2 replicas (r1, r2) on one machine. With
          semi-sync on, a commit is answered OK once one replica has it.
          DELAY=${DELAY}, SEMISYNC=${SEMISYNC}, HALF_WINDOW=${HALF_WINDOW}
Load:     each client sends one statement, waits for its OK, and sends the
          next. In the arrivals mode, new clients keep coming instead.
Measured: statements in progress, statements per second and seconds per
          statement, each from its own source.
TXT
  preflight
  work=$(mktemp -d)
  trap cleanup EXIT
  p "CREATE TABLE lab.work (id INT AUTO_INCREMENT PRIMARY KEY,
      payload LONGBLOB);
    CREATE TABLE lab.hot (id INT PRIMARY KEY, hits INT);
    INSERT INTO lab.hot VALUES (1, 0)"
  settings
  "${run}"
}

main "$@"
