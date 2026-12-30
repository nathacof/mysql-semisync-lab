# Shared paths. Everything the lab creates stays inside this folder
# (dbdeployer also keeps its catalog in ~/.dbdeployer).
LAB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# To keep the tools or the logs somewhere else, set these in local.env. Git ignores that file.
[ ! -f "$LAB/local.env" ] || source "$LAB/local.env"
REPO="${REPO:-$LAB/build/dbdeployer}"
DBD="${DBD:-$REPO/dbdeployer}"
DBD_TAG="${DBD_TAG:-v2.5.0}"
ORC_REPO="${ORC_REPO:-$LAB/build/orchestrator}"
LOG_DIR="${LOG_DIR:-$LAB/logs}"
MYSQL_SERIES="${MYSQL_SERIES:-8.4}"      # setup.sh takes the newest release that dbdeployer knows. For 8.0 that is 8.0.33
BINARIES="$LAB/mysql"
SANDBOXES="$LAB/sandboxes"

# Log every lab script run. Scripts called by another script share its log.
if [ -z "${LAB_LOG:-}" ]; then
   mkdir -p "$LOG_DIR"
   case "$(basename "$0")" in
      *orc*) slug=orchestrator-semisync ;;
      *)     slug=dbdeployer-semisync ;;
   esac
   export LAB_LOG="$LOG_DIR/$slug-$(date -Iseconds).log"
   exec > >(tee "$LAB_LOG") 2>&1
   echo "# command: $0 $*"
   echo "# ran on: $(uname -n), log: $LAB_LOG"
fi
