#!/usr/bin/env bash
# Builds the binlog server twice, from pinned versions: as published, and with the four patches in this folder.
#   bash build.sh          build both into build/binlogsrv/ at the top of the lab
#   bash build.sh --test   also run the test that comes with each patch
# Nothing is installed. The first run downloads the sources and their Go modules.
set -euo pipefail
# binlogsrv names this Go version, and its pinned Vitess doesn't compile with Go 1.27. Any Go from 1.21 on can fetch it.
export GOTOOLCHAIN=${BINLOGSRV_GO:-go1.25.3}
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); source "$HERE/../env.sh"
COMMIT=7890b544bdba3d9627c282b4b6c74c4c9146f18b
VITESS=v0.10.3-0.20251112080019-f40197c2a59d
OUT="$LAB/build/binlogsrv"; mkdir -p "$OUT"; cd "$OUT"

[ -d published ] || git clone -q https://github.com/planetscale/binlogsrv published
git -C published checkout -q "$COMMIT"
got=$(cd published && go list -m -f '{{.Version}}' vitess.io/vitess)
[ "$got" = "$VITESS" ] || { echo "STOPPED: binlogsrv asks for Vitess $got, and the patch is for $VITESS"; exit 1; }
(cd published && go mod download vitess.io/vitess && go build -o "$OUT/binlogsrv" ./cmd/binlogsrv)

rm -rf patched vitess; cp -r published patched
cp -r "$(cd published && go list -m -f '{{.Dir}}' vitess.io/vitess)" vitess; chmod -R u+w vitess
patch -s --fuzz=0 -d vitess -p1 <"$HERE/1-vitess-semi-sync-ack-sequence.patch"
for p in 2-binlogsrv-errant-gtid-owned 2b-binlogsrv-answer-gtid-owned 3-binlogsrv-serve-bind-address; do
   patch -s --fuzz=0 -d patched -p1 <"$HERE/$p.patch"
done
(cd patched && go mod edit -replace vitess.io/vitess=../vitess && go build -o "$OUT/binlogsrv-patched" ./cmd/binlogsrv)
echo "Built: $OUT/binlogsrv (as published) and $OUT/binlogsrv-patched"

if [ "${1:-}" = --test ]; then
   echo "Each patch comes with a test. They need no MySQL server"
   (cd vitess && go test ./go/mysql -run 'TestSemiSyncAckSequence' -count=1 -v | grep -E '^(---|ok|FAIL|PASS)')
   (cd patched && go test ./pkg/topology -count=1 -v | grep -E '^(---|ok|FAIL|PASS)')
fi
