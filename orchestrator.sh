#!/usr/bin/env bash
# Run Orchestrator against the lab.
# Usage: orchestrator.sh start [--no-semi-sync] | stop | status | build
# ORC_VERSION=percona (default), proxysql or openark (the original project, which needs MYSQL_SERIES=8.0)
set -euo pipefail
source "$(dirname "$0")/env.sh"
die() { echo "ERROR: $*" >&2; exit 1; }

ORC_VERSION="${ORC_VERSION:-percona}"
case "$ORC_VERSION" in
   percona)  url=percona commit=63daf1c3 ;;
   proxysql) url=ProxySQL commit=eb00eab1 ;;     # v4.32.1
   openark)  url=openark commit=v3.2.6 ;;        # its last release
   *) die "unknown ORC_VERSION: $ORC_VERSION" ;;
esac
[ "$ORC_VERSION" = percona ] || ORC_REPO="$ORC_REPO-$ORC_VERSION"     # each version in its own folder
ORC_COMMIT="${ORC_COMMIT:-$commit}"
ORC="${ORC:-$ORC_REPO/orchestrator}"
DIR="$LAB/orc"
PIDFILE="$DIR/orchestrator.pid"
API=http://127.0.0.1:3098/api

running() { [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null &&
   ps -o args= -p "$(cat "$PIDFILE")" | grep -qF -- "-config $DIR/orchestrator.conf.json"; }
api() { curl -fsS --noproxy '*' "$API/$1"; }

build() {
   [ -x "$ORC" ] && return
   if [ "$ORC_VERSION" = openark ] && [ "$ORC_COMMIT" = v3.2.6 ]; then
      # Its go.mod doesn't build with today's Go, so take the project's own release binary.
      local tar; tar=$(mktemp)
      curl -fsSL -o "$tar" https://github.com/openark/orchestrator/releases/download/v3.2.6/orchestrator-3.2.6-linux-amd64.tar.gz ||
         die "could not download orchestrator 3.2.6"
      echo "688fd3432a014628692a284d9bee06fbab5c7b5704bd3425d580a37b3eb3a9da  $tar" | sha256sum --check --quiet || die "bad checksum: orchestrator 3.2.6"
      mkdir -p "$ORC_REPO"
      tar -xzf "$tar" -C "$ORC_REPO" --strip-components=4 ./usr/local/orchestrator; rm -f "$tar"
      return
   fi
   command -v gcc >/dev/null || die "gcc is needed for SQLite: sudo apt install build-essential"
   command -v go >/dev/null || die "Go is not installed"
   [ -d "$ORC_REPO/.git" ] || git clone "https://github.com/$url/orchestrator.git" "$ORC_REPO"
   git -C "$ORC_REPO" switch --detach "$ORC_COMMIT"
   want=$(awk '$1=="go"{print $2; exit}' "$ORC_REPO/go.mod")
   have=$(cd / && GOTOOLCHAIN=local go env GOVERSION); have=${have#go}; have=${have%% *}
   if [ "$(printf '%s\n' "$want" "$have" | sort -V | head -1)" != "$want" ]; then
      export GOTOOLCHAIN=go1.27.5
   fi
   (cd "$ORC_REPO" && CGO_ENABLED=1 go build -mod=vendor -o orchestrator ./go/cmd/orchestrator)
}

start() {
   local priority="select 1"   # > 0: orchestrator manages semi-sync on this node
   case "${1:-}" in
      "") ;;
      --no-semi-sync) priority="" ;;
      *) die "unknown option: $1" ;;
   esac
   sb=${SB:-$(ls -d "$SANDBOXES"/rsandbox_"${MYSQL_SERIES//./_}"_* 2>/dev/null | tail -1)} || true   # SB: servers built by an experiment
   [ -n "$sb" ] || die "no sandbox; run $LAB/setup.sh"
   [ "$("$sb/r1" -u root -BN -e 'SELECT @@report_host')" = 127.0.0.1 ] ||
      die "sandbox predates orchestrator; run teardown.sh and setup.sh"
   build
   running && stop
   (exec 3<>/dev/tcp/127.0.0.1/3098) 2>/dev/null && die "something else is listening on 127.0.0.1:3098"
   mkdir -p "$DIR"
   # start from an empty database: the sandbox may have been rebuilt
   rm -f "$DIR/orchestrator.sqlite3"
   "$sb/p" -u root -e "CREATE USER IF NOT EXISTS orc@'127.0.0.1' IDENTIFIED BY 'orc_lab_only';
      GRANT ALL ON *.* TO orc@'127.0.0.1'"
   cat > "$DIR/orchestrator.conf.json" <<JSON
{
  "ListenAddress": "127.0.0.1:3098",
  "BackendDB": "sqlite",
  "SQLite3DataFile": "$DIR/orchestrator.sqlite3",
  "MySQLTopologyUser": "orc",
  "MySQLTopologyPassword": "orc_lab_only",
  "HostnameResolveMethod": "none",
  "MySQLHostnameResolveMethod": "@@report_host",
  "DiscoverByShowSlaveHosts": true,
  "InstancePollSeconds": 1,
  "RecoverMasterClusterFilters": ["*"],
  "RecoverIntermediateMasterClusterFilters": ["*"],
  "ApplyMySQLPromotionAfterMasterFailover": true,
  "DelayMasterPromotionIfSQLThreadNotUpToDate": true,
  "UseSuperReadOnly": true,
  "DetectSemiSyncEnforcedQuery": "$priority"${ORC_EXTRA:+,
  $ORC_EXTRA}
}
JSON
   # exec, so that $! is orchestrator itself and not a wrapping shell
   (cd "$ORC_REPO" && exec nohup "$ORC" -config "$DIR/orchestrator.conf.json" http \
      >"$DIR/orchestrator.log" 2>&1) &
   echo $! >"$PIDFILE"
   for _ in $(seq 30); do api health >/dev/null 2>&1 && break; sleep 1; done
   api health >/dev/null || die "orchestrator did not start; see $DIR/orchestrator.log"
   port=$("$sb/p" -u root -BN -e 'SELECT @@port')
   api "discover/127.0.0.1/$port" >/dev/null
   for _ in $(seq 30); do
      [ "$(api "cluster/127.0.0.1:$port" 2>/dev/null | grep -o '"IsLastCheckValid":true' | wc -l)" = 3 ] && break
      sleep 1
   done
   [ "$(api "cluster/127.0.0.1:$port" | grep -o '"IsLastCheckValid":true' | wc -l)" = 3 ] ||
      die "orchestrator did not discover all 3 nodes; see $DIR/orchestrator.log"
   echo "orchestrator is watching 3 nodes. Web UI: http://127.0.0.1:3098"
}

stop() {
   if running; then
      kill "$(cat "$PIDFILE")"
      for _ in $(seq 10); do running || break; sleep 1; done
      ! running || kill -9 "$(cat "$PIDFILE")"
      echo "orchestrator stopped"
   fi
   rm -f "$PIDFILE"
}

case "${1:-}" in
   build)  build ;;
   start)  start "${2:-}" ;;
   stop)   stop ;;
   status) running || die "orchestrator is not running"
           api clusters; echo ;;
   *)      die "usage: $0 start [--no-semi-sync] | stop | status | build" ;;
esac
