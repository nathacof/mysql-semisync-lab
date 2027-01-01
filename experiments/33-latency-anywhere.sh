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
#   way-back      the link that carries the answers back to the clients is full
#   burst         60 commits at once meet a steady load, four times: the load
#                 takes half or 80% of the links, and its clients wait or don't
#
# To prove that the checks can fail:
#   DELAY=none        add no delay. Every mode with a delay must fail, and burst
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
readonly CLIENT_PORT=4442     # the clients' link to the primary, in way-back
readonly BURST=60             # commits at once
readonly STEADY_LOADS="10 16" # commits a second, of the 20 that fit
readonly LOOK_BEFORE=20       # seconds of steady load before the burst
readonly LOOK_AFTER=40        # seconds of steady load after it

relays=()    # process ids of the two links
load=''      # process id of the load, while it runs
work=''      # folder for temporary files
statement='' # what every client sends, over and over
pattern=''   # matches that statement in the server's own tables
counter=''   # query that counts the finished statements
clients=()   # process ids of the clients behind their own link

usage() {
  echo "usage: $0 far|narrow|primary-disk|replica-disk|hot-row|applier" >&2
  echo "       |wrong-place|arrivals|way-back|burst" >&2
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

# Become one of MySQL's own programs. Run it in the background or in ( ).
#   $1  the program   the rest: its arguments
mysql_program() {
  local program=$1
  shift

  # It sets the paths that the MySQL programs need.
  set +u
  # shellcheck source=/dev/null
  source "${sb}/primary/sb_include" >/dev/null
  # shellcheck disable=SC2154 # sb_include sets it
  export LD_LIBRARY_PATH=${CLIENT_LD_LIBRARY_PATH}
  # shellcheck disable=SC2154 # and this one
  exec "${CLIENT_BASEDIR}/bin/${program}" \
    --defaults-file="${sb}/primary/my.sandbox.cnf" --user=root "$@"
}

# Clients that wait: each sends its next statement after the last one's OK.
# They keep their connections open, so a new connection costs nothing here.
#   $1  how many clients   $2  statements in all   $3  what they send
slap() {
  mysql_program mysqlslap --create-schema=lab --no-drop --delimiter=';' \
    --concurrency="$1" --number-of-queries="$2" --query="$3" >/dev/null
}

#   $1  how many clients
start_load() {
  slap "$1" 100000000 "${statement}" &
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
  local how=${2:-counted}
  local product
  local answer

  product=$(awk "BEGIN { printf \"%.2f\", ${rate} * ${seconds} }")
  answer=$(holds "${in_progress} > 0 &&
    (${product} - ${in_progress}) ^ 2 <=
    (${in_progress} * ${LAW_TOLERANCE} / 100) ^ 2")
  check "Little's Law holds with $1 clients" \
    "${rate} per second x ${seconds} seconds = ${product} in progress" \
    "${product} is within ${LAW_TOLERANCE}% of the ${in_progress} ${how}" \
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

# --- a full link back to the clients -----------------------------------------

# The clients' own link to the primary. All of them share it.
#   $1  bytes per second for the answers, 0 for no limit
open_client_link() {
  local cap=$1
  local primary_port

  if [[ ${DELAY} == none ]]; then
    cap=0
  fi
  note "the clients' link: answers get ${cap} bytes per second (0 = no limit)"
  cut_links
  require 10 "something else is listening on port ${CLIENT_PORT}" \
    port_is_free "${CLIENT_PORT}"
  primary_port=$(p 'SELECT @@port')
  python3 "${LABDIR}/delay.py" "${CLIENT_PORT}" "${primary_port}" 0 \
    "${cap}" shared &
  relays+=("$!")
  sleep 1
}

# One client behind that link. It writes down the seconds of each statement,
# as it saw them: from sending it until the whole answer was there.
#   $1  file for the seconds
client_behind_link() {
  mysql_program mysql --protocol=tcp --host=127.0.0.1 \
    --port="${CLIENT_PORT}" --unbuffered -vvv \
    < <(yes "${statement};" || true) \
    > >(grep --line-buffered -ao '^Query OK.*' >"$1" || true) 2>/dev/null
}

# Run clients behind the link and measure them from their own side: the server
# is done with an answer as soon as the network has taken it.
# Sets rate, seconds and in_progress. Every client always has one statement in
# progress, so that is the number of clients.
#   $1  clients   $2  seconds
run_clients_behind_link() {
  local i
  local began
  local rows
  local busy

  rm -f -- "${work:?}"/client.*
  for ((i = 0; i < $1; i++)); do
    : >"${work}/client.${i}"
    client_behind_link "${work}/client.${i}" &
    clients+=("$!")
  done
  sleep "${WARM_UP}"
  for ((i = 0; i < $1; i++)); do
    wc -l <"${work}/client.${i}" >"${work}/skip.${i}"
  done
  began=$(p "SELECT UNIX_TIMESTAMP(SYSDATE(6)), (${counter})")
  sleep "$2"
  rows=$(p "SELECT UNIX_TIMESTAMP(SYSDATE(6)), (${counter})")
  busy=$(p "SELECT COUNT(*) FROM performance_schema.processlist
    WHERE COMMAND = 'Query' AND ID <> CONNECTION_ID()")
  for ((i = 0; i < $1; i++)); do
    tail -n "+$(($(<"${work}/skip.${i}") + 1))" "${work}/client.${i}"
  done >"${work}/seconds"
  stop_clients
  in_progress=$1
  most=$1
  rate=$(echo "${began} ${rows}" | awk -v half="${HALF_WINDOW}" '{
    n = $4 - $2; if (half == "yes") n /= 2; printf "%.1f", n / ($3 - $1) }')
  # "Query OK, 0 rows affected (0.82 sec)", or "(1 min 2.34 sec)"
  seconds=$(awk -F'[()]' '{ split($2, t, " ")
      s += t[2] == "min" ? t[1] * 60 + t[3] : t[1]; n++ }
    END { printf "%.5f", n ? s / n : 0 }' "${work}/seconds")
  note "${rate} per second, ${seconds} seconds each, as the clients saw it" \
    "at the end the server was working on ${busy} of the $1"
}

stop_clients() {
  local pid

  for pid in "${clients[@]}"; do
    kill "${pid}" 2>/dev/null || true
    wait "${pid}" 2>/dev/null || true # it reports the signal
  done
  clients=()
}

run_way_back() {
  local most_answers=$((LINK_BYTES / BIG_ROW))
  local few_rate
  local answer

  counter="SELECT COUNT(*) FROM lab.work"
  statement="CALL lab.save_and_read()"
  "${sb}/p" -u root --delimiter=// -e "CREATE PROCEDURE lab.save_and_read()
    BEGIN
      INSERT INTO lab.work (payload) VALUES ('x');
      SELECT REPEAT('x', ${BIG_ROW}) AS page;
    END"
  note "each statement commits a small row and returns ${BIG_ROW} bytes"
  step "Before: ${MANY} clients, a link with no limit"
  open_client_link 0
  run_clients_behind_link "${MANY}" 8
  base_rate=${rate}

  step "Fill the link that carries the answers. ${FEW} clients"
  open_client_link "${LINK_BYTES}"
  run_clients_behind_link "${FEW}" 20
  check_law "${FEW}" "clients, each with one in progress"
  check_ceiling "${most_answers}"
  few_rate=${rate}
  step "${MANY} clients"
  run_clients_behind_link "${MANY}" 20
  check_law "${MANY}" "clients, each with one in progress"
  check_ceiling "${most_answers}"
  answer=$(holds "${rate} <= ${base_rate} / 2")
  check "The clients slowed down, and nobody told them to" \
    "the commit is done, but a client waits for the whole answer" \
    "${rate} per second is at most half of the ${base_rate} before" \
    "${answer}" yes
  answer=$(holds "${rate} <= 1.3 * ${few_rate}")
  check "More clients only wait longer" \
    "they stand in one line, and it moves no faster" \
    "${rate} per second is at most 1.3 times the ${few_rate}" \
    "${answer}" yes
  summary="SUMMARY way-back: before ${base_rate} per second. ${FEW} clients:"
  summary+=" ${few_rate}. ${MANY} clients: ${rate} per second x ${seconds}"
  summary+=" seconds"
  finish_slowed "The wait was the way back to the clients."
}

# --- a burst -----------------------------------------------------------------

# A new client for every commit, on a clock: late ones don't slow the next.
#   $1  commits a second   $2  seconds   $3  what they send
arrive_on_time() {
  local i
  local now
  local gap
  local began=${EPOCHREALTIME/./}
  local pids=()

  for ((i = 0; i < $1 * $2; i++)); do
    now=${EPOCHREALTIME/./}
    gap=$(awk "BEGIN { s = (${i} / $1) - (${now} - ${began}) / 1e6
      print (s > 0) ? s : 0 }")
    sleep "${gap}"
    "${sb}/p" -u root -e "$3" >/dev/null &
    pids+=("$!")
  done
  for i in "${pids[@]}"; do
    wait "${i}" || true # a missing row shows in the count
  done
}

# One steady load, and one burst in the middle of it.
# Sets before, worst and back: seconds.
#   $1  commits a second   $2  wait or arrive: do its clients wait for the OK?
one_burst() {
  local row="(payload) VALUES (REPEAT('x', ${BIG_ROW}))"
  local pause

  p "TRUNCATE TABLE lab.steady; TRUNCATE TABLE lab.burst;
    TRUNCATE TABLE performance_schema.events_statements_history_long"
  if [[ $2 == wait ]]; then
    # a random pause, so that they don't all commit at the same moment
    pause=$(awk "BEGIN {
      print 2 * (${MANY} / $1 - ${BIG_ROW} / ${LINK_BYTES}) }")
    slap "${MANY}" 100000000 \
      "INSERT INTO lab.steady ${row}; DO SLEEP(${pause} * RAND())" &
  else
    arrive_on_time "$1" $((LOOK_BEFORE + LOOK_AFTER)) \
      "INSERT INTO lab.steady ${row}" &
  fi
  load=$!
  sleep "${LOOK_BEFORE}"
  (slap "${BURST}" "${BURST}" "INSERT INTO lab.burst ${row}")
  sleep $((LOOK_AFTER - 5))
  # started, and how long it took. Both in seconds, from the server's timer
  p "SELECT IF(DIGEST_TEXT LIKE '%burst%', 'burst', 'steady'),
      TIMER_START / 1e12, TIMER_WAIT / 1e12
    FROM performance_schema.events_statements_history_long
    WHERE DIGEST_TEXT LIKE 'INSERT INTO%' AND TIMER_WAIT > 0
    ORDER BY TIMER_START" >"${work}/burst.$1.$2"
  stop_load
  require "${LONG_WAIT}" "commits are still waiting" no_inserts
  require "${LONG_WAIT}" "the replicas are behind" replicas_caught_up
  summarize_burst "${work}/burst.$1.$2" >"${work}/summary"
  read -r pace before worst back burst_took <"${work}/summary"
  note "$1 a second, clients that $2: really ${pace} a second." \
    "typical wait before ${before} seconds, worst after ${worst}" \
    "the burst took ${burst_took} seconds, steady again after ${back}"
  if [[ ${back} == -1 ]]; then
    die "it never got steady again in the $((LOOK_AFTER - 8)) seconds after"
  fi
}

no_inserts() {
  local busy

  busy=$(p "SELECT COUNT(*) FROM performance_schema.processlist
    WHERE COMMAND = 'Query' AND INFO LIKE 'INSERT INTO%'
      AND ID <> CONNECTION_ID()")
  [[ ${busy} == 0 ]]
}

# Prints: steady commits a second before the burst, their typical wait then,
# their worst wait after it, when it was steady again, and how long the burst
# took. Steady again: the first of 3 seconds in a row in which the typical
# commit waits at most 0.2 seconds, or twice what it waited before. -1: never.
summarize_burst() {
  awk -v look="${LOOK_BEFORE}" -v after="${LOOK_AFTER}" '
    function median(list, n,   i, j, t) {
      for (i = 2; i <= n; i++) {
        t = list[i]
        for (j = i - 1; j > 0 && list[j] > t; j--) list[j + 1] = list[j]
        list[j + 1] = t
      }
      return n ? list[int((n + 1) / 2)] : 0
    }
    $1 == "burst" && !t0 { t0 = $2 }
    $1 == "burst" && $2 + $3 > done { done = $2 + $3 }
    $1 == "steady" { start[++n] = $2; took[n] = $3 }
    END {
      if (!t0) t0 = start[1] + look
      for (i = 1; i <= n; i++) {
        t = start[i] - t0
        if (t < 0 && t >= -look + 5) { b[++bn] = took[i] }
        if (t + took[i] >= 0 && t < after && took[i] > worst) worst = took[i]
      }
      before = median(b, bn)
      limit = before * 2 > 0.2 ? before * 2 : 0.2
      for (s = 0; s < after - 8; s++) {
        m = 0; split("", one)
        for (i = 1; i <= n; i++)
          if (start[i] - t0 >= s && start[i] - t0 < s + 1) one[++m] = took[i]
        calm = (m && median(one, m) <= limit) ? calm + 1 : 0
        if (calm == 3) break
      }
      printf "%.1f %.3f %.2f %d %.2f\n", bn / (look - 5), before, worst,
        calm == 3 ? s - 2 : -1, done ? done - t0 : 0
    }' "$1"
}

run_burst() {
  local rate_wanted
  local kind
  local answer
  local line=$((BURST * BIG_ROW / LINK_BYTES))
  local key
  local again_wait
  local again_arrive
  declare -A again

  p "CREATE TABLE lab.steady LIKE lab.work;
    CREATE TABLE lab.burst LIKE lab.work;
    SET GLOBAL max_connections = 1000;
    UPDATE performance_schema.setup_consumers SET ENABLED = 'YES'
      WHERE NAME = 'events_statements_history_long'"
  step "Make both links narrow, with rows of ${BIG_ROW} bytes"
  note "$((LINK_BYTES / BIG_ROW)) commits a second fit"
  add_links 0 "${LINK_BYTES}"
  summary="SUMMARY burst: worst wait and steady again after, in seconds."
  for rate_wanted in ${STEADY_LOADS}; do
    for kind in wait arrive; do
      step "${rate_wanted} commits a second, then ${BURST} at once" \
        "the steady clients ${kind}"
      one_burst "${rate_wanted}" "${kind}"
      key="${rate_wanted}-${kind}"
      again["${key}"]=${back}
      summary+=" ${key}: ${worst}, ${back}."
      answer=$(holds "${before} > 0 && ${before} < 0.3")
      check "Before the burst, nobody waits long" \
        "the links have room to spare" \
        "the typical commit took ${before} seconds, under 0.3" \
        "${answer}" yes
      answer=$(holds "${worst} >= 0.75 * ${line}")
      check "The steady clients pay for the burst" \
        "${BURST} rows take ${line} seconds on the link, and they go first" \
        "the worst wait was ${worst} seconds, at least 75% of ${line}" \
        "${answer}" yes
    done
    again_wait=${again["${rate_wanted}-wait"]}
    again_arrive=${again["${rate_wanted}-arrive"]}
    answer=$(holds "${again_wait} <= 2 * ${line}")
    check "Clients that wait: steady again soon" \
      "while they wait they send nothing, so the line ends with the burst" \
      "${again_wait} seconds, at most twice the ${line}" "${answer}" yes
  done
  # the last load is the one that leaves the least room
  answer=$(holds "${again_arrive} >= 2 * ${again_wait} &&
    ${again_arrive} > ${line}")
  check "Clients that don't wait: it takes at least twice as long" \
    "new ones keep joining, so only the room to spare shortens the line" \
    "${again_arrive} seconds against ${again_wait}, and more than ${line}" \
    "${answer}" yes
  finish "A burst makes everybody wait, also those who didn't send it." \
    "Clients that wait stop sending, and that ends the line early." \
    "${summary}"
}

# --- start and end -----------------------------------------------------------

cleanup() {
  stop_load
  stop_clients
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
    way-back) title="The way back to the clients is full" run=run_way_back ;;
    burst) title="A burst meets a steady load" run=run_burst ;;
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
