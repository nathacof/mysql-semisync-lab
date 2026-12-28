#!/usr/bin/env bash
# Self-fencing watchdog, meant to run ON THE PRIMARY'S HOST next to its
# orchestrator raft member. It is a lab prototype, not part of orchestrator.
# usage: fence.sh SANDBOX_DIR RAFT_HEALTH_URL GRACE_SECONDS sql|kill
# When the local raft member has not reported "healthy" for GRACE_SECONDS
# (no answer counts as not healthy), it fences the local mysqld:
#   sql   SET GLOBAL super_read_only = 1
#   kill  kill -9 mysqld and its supervisor
# Lines starting "FENCE" carry a timestamp in seconds for the experiment to read.
sb=$1 url=$2 grace=$3 how=$4
now() { date +%s.%N; }
since=
echo "watchdog: fencing method=$how grace=${grace}s"
while sleep 0.2; do
   if [ "$(curl -s -m 0.5 --noproxy '*' "$url")" = '"healthy"' ]; then since=; continue; fi
   [ -n "$since" ] || since=$(now)
   awk -v a="$(now)" -v b="$since" -v g="$grace" 'BEGIN{exit !(a-b>=g)}' || continue
   echo "FENCE start $(now): local raft member not healthy for ${grace}s"
   if [ "$how" = kill ]; then
      pid=$(cat "$sb"/primary/data/*.pid)
      safe=$(ps -o ppid= -p "$pid" | tr -d ' ')
      ps -o args= -p "$safe" | grep -q mysqld_safe && kill -9 "$safe" "$pid"
      while kill -0 "$pid" 2>/dev/null; do sleep 0.05; done
      echo "FENCE done $(now): mysqld is gone"
   else
      "$sb/p" -u root -e "SET GLOBAL super_read_only = 1" &&
         echo "FENCE done $(now): super_read_only is set"
   fi
   exit 0
done
