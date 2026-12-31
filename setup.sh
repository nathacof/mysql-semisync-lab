#!/usr/bin/env bash
# Build dbdeployer and deploy 1 primary + 2 replicas with lossless semi-sync.
# Usage: setup.sh [--plain|--fetch]
#   --plain   ordinary asynchronous replication with GTIDs and MySQL's default settings, to turn
#             semi-sync on by hand as post 101 does. verify.sh and the experiments need the other one.
#   --fetch   only download and unpack MySQL, and start nothing. The experiments with private networks
#             need no more than that.
set -euo pipefail
plain= fetch=
case "${1:-}" in "") ;; --plain) plain=1 ;; --fetch) fetch=1 ;; *) echo "usage: $0 [--plain|--fetch]" >&2; exit 2 ;; esac
source "$(dirname "$0")/env.sh"
die() { echo "ERROR: $*" >&2; exit 1; }

if [ ! -x "$DBD" ]; then
   command -v git >/dev/null || die "git is not installed"
   command -v go  >/dev/null || die "Go 1.21+ is not installed (https://go.dev/doc/install)"
   # dbdeployer needs Go 1.23+. An older Go (1.21+) can fetch a newer toolchain,
   # but only by its full version: go.mod says "go 1.23", which names no release.
   have=$(cd / && GOTOOLCHAIN=local go env GOVERSION)
   have=${have#go}; have=${have%% *}
   if [ "$(printf '%s\n' 1.23 "$have" | sort -V | head -1)" != 1.23 ]; then
      [ "$(printf '%s\n' 1.21 "$have" | sort -V | head -1)" = 1.21 ] ||
         die "Go $have is too old; install 1.23+ (https://go.dev/doc/install)"
      export GOTOOLCHAIN=go1.27.5
      echo "Go $have found; building with $GOTOOLCHAIN (downloaded into the Go module cache)"
   fi
   [ -d "$REPO/.git" ] || git clone https://github.com/ProxySQL/dbdeployer.git "$REPO"
   git -C "$REPO" switch --detach "$DBD_TAG"
   (cd "$REPO" && go build -o dbdeployer .)
fi

version="${MYSQL_VERSION:-}"
if [ -z "$version" ]; then
   mkdir -p "$LAB/downloads" "$BINARIES"
   cd "$LAB/downloads"
   ls mysql-"$MYSQL_SERIES".*-minimal.tar.xz >/dev/null 2>&1 ||
      "$DBD" downloads get-by-version "$MYSQL_SERIES" --newest --minimal
   tarball=$(ls mysql-"$MYSQL_SERIES".*-minimal.tar.xz | sort -V | tail -1)
   version=$(echo "$tarball" | sed -E 's/^mysql-([0-9]+\.[0-9]+\.[0-9]+).*/\1/')
   [ -d "$BINARIES/$version" ] ||
      "$DBD" unpack "$tarball" --sandbox-binary="$BINARIES"
   cd "$LAB"
fi
base="$BINARIES/$version"
[ -x "$base/bin/mysqld" ] || die "no mysqld in $base"

# Ubuntu/Pop!_OS 24.04 ships libaio.so.1t64; the MySQL tarball wants libaio.so.1.
# Link it inside the lab only, so no sudo and no system change.
if ldd "$base/bin/mysqld" | grep 'libaio.so.1 => not found' >/dev/null; then
   t64=$(ldconfig -p | awk '/libaio\.so\.1t64/ {print $NF; exit}')
   [ -n "$t64" ] || die "libaio is missing: sudo apt install libaio1t64"
   mkdir -p "$base/lib/private"
   ln -sf "$t64" "$base/lib/libaio.so.1"
   ln -sf "$t64" "$base/lib/private/libaio.so.1"
fi
# The 8.4 glibc2.17 client wants ncurses 5, which 24.04 no longer packages.
# libncurses.so.6 cannot stand in (different symbol versions), so unpack
# Ubuntu 22.04's libraries into the lab. Checksums are pinned; no sudo.
export LD_LIBRARY_PATH="$base/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
if ldd "$base/bin/mysql" | grep -E 'lib(ncurses|tinfo)\.so\.5 => not found' >/dev/null; then
   pool=http://archive.ubuntu.com/ubuntu/pool/universe/n/ncurses
   tmp=$(mktemp -d "$LAB/downloads/ncurses5.XXXXXX")
   while read -r sum deb; do
      curl -fsS -o "$tmp/$deb" "$pool/$deb" || die "could not download $pool/$deb"
      echo "$sum  $tmp/$deb" | sha256sum --check --quiet || die "bad checksum: $deb"
      dpkg-deb -x "$tmp/$deb" "$tmp/root"
   done <<'DEBS'
ced0914b02b9ea9b1a221c1d273eb454dbb2630a9a2976043044a99be5495a28 libtinfo5_6.3-2ubuntu0.4_amd64.deb
8f6b2c20b89e6e55bb3592cba2eab77fcb654a8f1485ed595bebc697863de9fc libncurses5_6.3-2ubuntu0.4_amd64.deb
DEBS
   cp -P "$tmp"/root/lib/x86_64-linux-gnu/lib{ncurses,tinfo}.so.5* "$base/lib/"
fi
for bin in mysqld mysql; do
   missing=$(ldd "$base/bin/$bin" | grep 'not found' || true)
   [ -z "$missing" ] || die "$bin has missing libraries:
$missing"
done
[ -z "$fetch" ] || { echo "MySQL $version is in $base"; exit 0; }

sandbox="$SANDBOXES/rsandbox_${version//./_}"
[ ! -d "$sandbox" ] || die "$sandbox exists; run ./teardown.sh first"

# loose- : tolerated while mysqld initializes, before the plugins are loaded.
opts=(
   loose-rpl_semi_sync_source_wait_point=AFTER_SYNC
   loose-rpl_semi_sync_source_timeout=4294967295
   loose-rpl_semi_sync_source_wait_no_replica=ON
   loose-rpl_semi_sync_source_wait_for_replica_count=1
   sync_binlog=1
   innodb_flush_log_at_trx_commit=1
   sync_relay_log=1
   report-host=127.0.0.1    # so orchestrator can reach each replica
)
[ -z "$plain" ] || opts=(report-host=127.0.0.1)
args=()
for o in "${opts[@]}"; do args+=(--my-cnf-options="$(names "$o")"); done

mkdir -p "$SANDBOXES"

# The template and flag names below are dbdeployer's own.
args+=(--defaults=master-name:primary --defaults=master-abbr:p
       --defaults=slave-prefix:replica --defaults=slave-abbr:r)

if [ -z "$plain" ]; then
# Below MySQL 9.2 dbdeployer loads the deprecated plugins. Load the
# source/replica ones instead, and name the sandbox nodes to match.
both='plugin-load="rpl_semi_sync_source=semisync_source.so;rpl_semi_sync_replica=semisync_replica.so"'
both=$(names "$both")
echo "$both" >"$LAB/source-plugin.cnf"    # both on every node, so a replica
echo "$both" >"$LAB/replica-plugin.cnf"   # can be promoted
args+=(--semi-sync --super-read-only-slaves
       --use-template=semisync_master_options:"$LAB/source-plugin.cnf"
       --use-template=semisync_slave_options:"$LAB/replica-plugin.cnf")
fi
"$DBD" deploy replication "$version" --nodes=3 --flavor=mysql \
   --gtid --disable-mysqlx "${args[@]}" \
   --sandbox-binary="$BINARIES" --sandbox-home="$SANDBOXES" ${DEPLOY_FLAGS:-}

echo
echo "Ready: $sandbox"
echo "Clients: $sandbox/p (primary), r1 and r2 (replicas)"
if [ -n "$plain" ]; then echo "Semi-sync is not loaded. Post 101 shows how to turn it on."; else echo "Next:  bash verify.sh"; fi
