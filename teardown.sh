#!/usr/bin/env bash
# Delete the lab's sandboxes, data included. Binaries and downloads are kept.
set -euo pipefail
source "$(dirname "$0")/env.sh"
[ ! -f "$LAB/orchestrator.sh" ] || bash "$LAB/orchestrator.sh" stop
# raft experiments: nodes, network relay and watchdog, if a run was interrupted
for f in "$LAB"/raft/*.pid "$LAB"/raft/n?/pid; do
   [ ! -f "$f" ] || { kill -9 "$(cat "$f")" 2>/dev/null || true; rm -f "$f"; }
done
for sb in "$SANDBOXES"/rsandbox_*; do
   [ -d "$sb" ] || continue
   "$DBD" delete "$(basename "$sb")" --skip-confirm --sandbox-home="$SANDBOXES"
done
