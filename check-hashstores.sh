#!/usr/bin/env bash
set -euo pipefail

DRYRUN=0
FORCE=0

# -------------------------------
# Helper: logging
# -------------------------------

log() {
  echo "[INFO] $*"
}

warn() {
  echo "[WARN] $*" >&2
}

err() {
  echo "[ERROR] $*" >&2
}

# -------------------------------
# Paths / defaults
# -------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STBB_IMAGE="${STBB_IMAGE:-stbb:latest}"
STBB_BUILD_DIR="${STBB_BUILD_DIR:-$SCRIPT_DIR}"
MAX_IMAGE_AGE_DAYS="${MAX_IMAGE_AGE_DAYS:-60}"

# Prefer lowercase dockerfile if it exists, otherwise fallback to Dockerfile
if [ -f "$STBB_BUILD_DIR/dockerfile" ]; then
  STBB_DOCKERFILE_DEFAULT="$STBB_BUILD_DIR/dockerfile"
elif [ -f "$STBB_BUILD_DIR/Dockerfile" ]; then
  STBB_DOCKERFILE_DEFAULT="$STBB_BUILD_DIR/Dockerfile"
else
  STBB_DOCKERFILE_DEFAULT="$STBB_BUILD_DIR/dockerfile"
fi

STBB_DOCKERFILE="${STBB_DOCKERFILE:-$STBB_DOCKERFILE_DEFAULT}"

# -------------------------------
# Dependency checks
# -------------------------------

check_command() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    err "Required command not found: $cmd"
    exit 1
  fi
}

check_docker_compose() {
  if ! docker compose version >/dev/null 2>&1; then
    err "'docker compose' is not available or not working."
    err "Please install Docker Compose v2."
    exit 1
  fi
}

check_python_yaml() {
  if ! python3 - <<'PY' >/dev/null 2>&1
import yaml
PY
  then
    err "python3 module 'yaml' (PyYAML) is not installed."
    err "Install it with: sudo apt install python3-yaml"
    exit 1
  fi
}

docker_image_exists() {
  local image="$1"
  docker image inspect "$image" >/dev/null 2>&1
}

image_too_old() {
  local image="$1"
  local max_age_days="$2"
  local created created_ts now_ts age_days

  created="$(docker image inspect "$image" --format '{{.Created}}' 2>/dev/null || echo "")"

  if [ -z "$created" ]; then
    return 0
  fi

  created_ts="$(date -d "$created" +%s)"
  now_ts="$(date +%s)"
  age_days=$(( (now_ts - created_ts) / 86400 ))

  log "STBB image age: ${age_days} days"

  if [ "$age_days" -ge "$max_age_days" ]; then
    return 0
  fi

  return 1
}

build_stbb_image_if_needed() {
  log "Max allowed STBB image age: ${MAX_IMAGE_AGE_DAYS} days"

  if docker_image_exists "$STBB_IMAGE"; then
    if image_too_old "$STBB_IMAGE" "$MAX_IMAGE_AGE_DAYS"; then
      warn "STBB image is older than ${MAX_IMAGE_AGE_DAYS} days. Rebuilding."
    else
      log "STBB image already exists and is recent enough: $STBB_IMAGE"
      return 0
    fi
  else
    warn "STBB image not found locally: $STBB_IMAGE"
    log "Trying to build it automatically..."
  fi

  if [ ! -d "$STBB_BUILD_DIR" ]; then
    err "STBB build directory not found: $STBB_BUILD_DIR"
    exit 1
  fi

  if [ ! -f "$STBB_DOCKERFILE" ]; then
    err "No Dockerfile found for STBB build."
    err "Expected one of these:"
    err "  - $STBB_BUILD_DIR/dockerfile"
    err "  - $STBB_BUILD_DIR/Dockerfile"
    exit 1
  fi

  log "Using build directory : $STBB_BUILD_DIR"
  log "Using Dockerfile      : $STBB_DOCKERFILE"
  log "Building image        : $STBB_IMAGE"

  docker build -t "$STBB_IMAGE" -f "$STBB_DOCKERFILE" "$STBB_BUILD_DIR"

  if ! docker_image_exists "$STBB_IMAGE"; then
    err "Image build finished but image still not found: $STBB_IMAGE"
    exit 1
  fi

  log "STBB image build successful."
}

# -------------------------------
# Argument parsing
# -------------------------------

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)
      DRYRUN=1
      shift
      ;;
    --force)
      FORCE=1
      shift
      ;;
    -*)
      err "Unknown option: $1"
      echo "Usage:"
      echo "  check-hashstores.sh [--dry-run] [--force] [compose_file]"
      exit 1
      ;;
    *)
      break
      ;;
  esac
done

if [ $# -gt 1 ]; then
  echo "Usage:"
  echo "  check-hashstores.sh [--dry-run] [--force] [compose_file]"
  echo
  echo "Examples:"
  echo "  check-hashstores.sh"
  echo "  check-hashstores.sh --dry-run"
  echo "  check-hashstores.sh --force"
  echo "  check-hashstores.sh /path/to/docker-compose.yml"
  exit 1
fi

COMPOSE_FILE="${1:-}"

# -------------------------------
# Dependency verification
# -------------------------------

log "Checking dependencies..."

check_command docker
check_command python3
check_command realpath
check_command awk
check_command sed
check_command grep
check_command mktemp
check_command date

check_docker_compose
check_python_yaml
build_stbb_image_if_needed

log "All dependencies OK."
echo

# -------------------------------
# Compose file handling
# -------------------------------

find_compose_file() {
  local candidates=(
    "compose.yml"
    "compose.yaml"
    "docker-compose.yml"
    "docker-compose.yaml"
  )

  for f in "${candidates[@]}"; do
    if [ -f "$f" ]; then
      echo "$f"
      return 0
    fi
  done

  return 1
}

if [ -z "$COMPOSE_FILE" ]; then
  if ! COMPOSE_FILE="$(find_compose_file)"; then
    err "No compose file found in the current directory."
    exit 1
  fi
fi

if [ ! -f "$COMPOSE_FILE" ]; then
  err "Compose file not found: $COMPOSE_FILE"
  exit 1
fi

COMPOSE_FILE="$(realpath "$COMPOSE_FILE")"

compose_cmd() {
  docker compose -f "$COMPOSE_FILE" "$@"
}

# -------------------------------
# Compose parsing helpers
# -------------------------------

get_storj_services() {
python3 - "$COMPOSE_FILE" <<'PY'
import sys
from pathlib import Path

try:
    import yaml
except ImportError:
    print("ERROR: python3-yaml is missing", file=sys.stderr)
    sys.exit(2)

compose_file = Path(sys.argv[1]).resolve()

with compose_file.open("r", encoding="utf-8") as f:
    data = yaml.safe_load(f)

services = data.get("services", {})

for name, svc in services.items():
    image = str(svc.get("image", "")).lower()
    vols = svc.get("volumes", [])

    has_app_config = False
    for v in vols:
        if isinstance(v, dict):
            if v.get("target") == "/app/config":
                has_app_config = True
                break
        elif isinstance(v, str):
            parts = v.split(":")
            if len(parts) >= 2 and parts[1] == "/app/config":
                has_app_config = True
                break

    if has_app_config and "storjlabs/storagenode" in image:
        print(name)
PY
}

get_watchtower_service() {
python3 - "$COMPOSE_FILE" <<'PY'
import sys
from pathlib import Path

try:
    import yaml
except ImportError:
    print("ERROR: python3-yaml is missing", file=sys.stderr)
    sys.exit(2)

compose_file = Path(sys.argv[1]).resolve()

with compose_file.open("r", encoding="utf-8") as f:
    data = yaml.safe_load(f)

services = data.get("services", {})

for name, svc in services.items():
    image = str(svc.get("image", "")).lower()
    if "watchtower" in image:
        print(name)
        sys.exit(0)

sys.exit(0)
PY
}

resolve_config_source() {
  local compose_file="$1"
  local service_name="$2"

  python3 - "$compose_file" "$service_name" <<'PY'
import sys
from pathlib import Path

try:
    import yaml
except ImportError:
    print("ERROR: python3-yaml is missing", file=sys.stderr)
    sys.exit(2)

compose_file = Path(sys.argv[1]).resolve()
service_name = sys.argv[2]
base_dir = compose_file.parent

with compose_file.open("r", encoding="utf-8") as f:
    data = yaml.safe_load(f)

services = data.get("services", {})
if service_name not in services:
    print(f"ERROR: Service '{service_name}' not found", file=sys.stderr)
    sys.exit(3)

service = services[service_name]
volumes = service.get("volumes", [])

def resolve(src):
    p = Path(src)
    return str(p if p.is_absolute() else (base_dir / p).resolve())

for v in volumes:
    if isinstance(v, dict):
        target = v.get("target")
        source = v.get("source")
        vtype = v.get("type", "bind")
        if target == "/app/config" and source and vtype == "bind":
            print(resolve(source))
            sys.exit(0)
    elif isinstance(v, str):
        parts = v.split(":")
        if len(parts) >= 2 and parts[1] == "/app/config":
            print(resolve(parts[0]))
            sys.exit(0)

print(f"ERROR: no /app/config mount found for service '{service_name}'", file=sys.stderr)
sys.exit(4)
PY
}

service_is_running() {
  local service_name="$1"
  local cid running

  cid="$(compose_cmd ps -q "$service_name" 2>/dev/null || true)"
  if [ -z "$cid" ]; then
    return 1
  fi

  running="$(docker inspect -f '{{.State.Running}}' "$cid" 2>/dev/null || echo false)"
  [ "$running" = "true" ]
}

# -------------------------------
# Discover eligible services
# -------------------------------

mapfile -t SERVICES < <(get_storj_services)

if [ ${#SERVICES[@]} -eq 0 ]; then
  err "No Storj node services found."
  err "Current rule: image contains 'storjlabs/storagenode' and service has an /app/config mount."
  exit 1
fi

WATCHTOWER_SERVICE="$(get_watchtower_service || true)"
WATCHTOWER_WAS_RUNNING=0

# -------------------------------
# User selection
# -------------------------------

echo "Available Storj nodes:"
for i in "${!SERVICES[@]}"; do
  idx=$((i + 1))
  svc="${SERVICES[$i]}"
  printf '  %d) %s\n' "$idx" "$svc"
done
echo "  a) All"
echo "  q) Quit"
echo

read -rp "Which nodes do you want to scan? (for example: 1 3 4 or a): " choice

if [[ "$choice" == "q" || "$choice" == "Q" ]]; then
  exit 0
fi

SELECTED_SERVICES=()
ALL_SELECTED=0

if [[ "$choice" == "a" || "$choice" == "A" ]]; then
  SELECTED_SERVICES=("${SERVICES[@]}")
  ALL_SELECTED=1
else
  for token in $choice; do
    if ! [[ "$token" =~ ^[0-9]+$ ]]; then
      err "Invalid selection: $token"
      exit 1
    fi
    if [ "$token" -lt 1 ] || [ "$token" -gt "${#SERVICES[@]}" ]; then
      err "Selection out of range: $token"
      exit 1
    fi
    svc="${SERVICES[$((token - 1))]}"
    SELECTED_SERVICES+=("$svc")
  done
fi

mapfile -t SELECTED_SERVICES < <(printf '%s\n' "${SELECTED_SERVICES[@]}" | awk '!seen[$0]++')

# -------------------------------
# Determine runtime state only for selected services
# -------------------------------

declare -A SERVICE_STATUS
RUNNING_SELECTED=()

for svc in "${SELECTED_SERVICES[@]}"; do
  if service_is_running "$svc"; then
    SERVICE_STATUS["$svc"]="RUNNING"
    RUNNING_SELECTED+=("$svc")
  else
    SERVICE_STATUS["$svc"]="STOPPED"
  fi
done

echo
echo "Selected Storj node(s):"
for svc in "${SELECTED_SERVICES[@]}"; do
  echo "  - $svc [${SERVICE_STATUS[$svc]}]"
done
echo

if [ ${#RUNNING_SELECTED[@]} -gt 0 ]; then
  echo "The following selected Storj node(s) are still running:"
  for svc in "${RUNNING_SELECTED[@]}"; do
    echo "  - $svc"
  done
  echo

  if [ -n "$WATCHTOWER_SERVICE" ] && service_is_running "$WATCHTOWER_SERVICE"; then
    WATCHTOWER_WAS_RUNNING=1
    echo "Watchtower is also running and will be stopped temporarily:"
    echo "  - $WATCHTOWER_SERVICE"
    echo
  fi

  echo "A consistent scan requires the selected Storj node(s) to be stopped temporarily."
  echo "If watchtower is running, it will also be stopped temporarily so it cannot start or update anything unexpectedly."
  echo "At the end, only services that were already running before the scan will be started again."
  echo

  if [ "$DRYRUN" -eq 1 ]; then
    echo "[DRY RUN] The script would ask for permission to stop the selected Storj node(s) and watchtower if needed."
    echo
  elif [ "$FORCE" -eq 1 ]; then
    echo "[FORCE] Proceeding without confirmation."
    echo
  else
    echo "----------------------------------------"
    echo "CONSISTENT SCAN REQUIRES STOPPING SERVICES"
    echo "----------------------------------------"
    echo
    echo "The script will:"
    echo "  1) Stop watchtower first, if it is currently running"
    echo "  2) Stop the selected running Storj nodes"
    echo "  3) Run the hashstore scan"
    echo "  4) Start previously running services again at the end"
    echo
    read -rp "Do you want to continue? [y/N]: " answer
    case "${answer,,}" in
      y|yes)
        echo
        ;;
      *)
        echo
        echo "Aborted by user."
        exit 1
        ;;
    esac
  fi
fi

# -------------------------------
# Output preparation
# -------------------------------

OUTDIR="${HASHSTORE_OUTDIR:-./hashstore-reports}"
STAMP="$(date +%F_%H-%M-%S)"
mkdir -p "$OUTDIR"

COMBINED_OUTFILE=""
COMBINED_LATEST=""

declare -A NODE_OUTFILES
declare -A NODE_LATEST_LINKS

for svc in "${SELECTED_SERVICES[@]}"; do
  NODE_OUTFILES["$svc"]="$OUTDIR/${svc}-hashstore-${STAMP}.txt"
  NODE_LATEST_LINKS["$svc"]="$OUTDIR/${svc}-latest.txt"
done

if [ "$ALL_SELECTED" -eq 1 ]; then
  COMBINED_OUTFILE="$OUTDIR/all-hashstore-${STAMP}.txt"
  COMBINED_LATEST="$OUTDIR/all-latest.txt"
fi

if [ "$DRYRUN" -eq 1 ]; then
  echo "[DRY RUN] Summary of planned actions:"
  echo
  for svc in "${SELECTED_SERVICES[@]}"; do
    config_source="$(resolve_config_source "$COMPOSE_FILE" "$svc")"

    echo "Service      : $svc"
    echo "Initial state: ${SERVICE_STATUS[$svc]}"
    echo "Config path  : $config_source"
    echo "Output file  : ${NODE_OUTFILES[$svc]}"
    if printf '%s\n' "${RUNNING_SELECTED[@]:-}" | grep -qx "$svc"; then
      echo "Action       : stop -> scan -> start-at-end"
    else
      echo "Action       : scan only"
    fi
    echo
  done

  if [ "$ALL_SELECTED" -eq 1 ]; then
    echo "Combined file: $COMBINED_OUTFILE"
    echo "Latest link  : $COMBINED_LATEST"
    echo
  fi

  if [ "$WATCHTOWER_WAS_RUNNING" -eq 1 ]; then
    echo "Watchtower   : $WATCHTOWER_SERVICE"
    echo "Action       : stop-before-scan -> start-at-end"
    echo
  fi

  exit 0
fi

# -------------------------------
# Stop watchtower and selected running nodes
# -------------------------------

if [ ${#RUNNING_SELECTED[@]} -gt 0 ]; then
  if [ "$WATCHTOWER_WAS_RUNNING" -eq 1 ]; then
    log "Stopping watchtower..."
    log "  -> stopping $WATCHTOWER_SERVICE"
    compose_cmd stop "$WATCHTOWER_SERVICE"
    echo
  fi

  log "Stopping selected running Storj node(s)..."
  for svc in "${RUNNING_SELECTED[@]}"; do
    log "  -> stopping $svc"
    compose_cmd stop "$svc"
  done
  echo
fi

# -------------------------------
# Prepare combined file if needed
# -------------------------------

if [ "$ALL_SELECTED" -eq 1 ]; then
  {
    echo "# Combined hashstore report"
    echo "# Generated      : $(date -Is)"
    echo "# Compose file   : $COMPOSE_FILE"
    echo "# Selection mode : ALL"
    echo "#"
    echo "# Included node reports:"
    for svc in "${SELECTED_SERVICES[@]}"; do
      echo "#   - $svc -> ${NODE_OUTFILES[$svc]}"
    done
    echo
    echo "============================================================"
    echo "INDEX"
    echo "============================================================"
    echo
    for svc in "${SELECTED_SERVICES[@]}"; do
      echo "Service      : $svc"
      echo "Initial state: ${SERVICE_STATUS[$svc]}"
      echo "Output file  : ${NODE_OUTFILES[$svc]}"
      echo "Latest link  : ${NODE_LATEST_LINKS[$svc]}"
      echo
    done
    echo "Combined file: $COMBINED_OUTFILE"
    echo "Combined link: $COMBINED_LATEST"
    echo
    echo "============================================================"
    echo "BEGIN REPORT DATA"
    echo "============================================================"
    echo
  } > "$COMBINED_OUTFILE"
fi

# -------------------------------
# Run scans
# -------------------------------

for svc in "${SELECTED_SERVICES[@]}"; do
  config_source="$(resolve_config_source "$COMPOSE_FILE" "$svc")"
  outfile="${NODE_OUTFILES[$svc]}"
  latest="${NODE_LATEST_LINKS[$svc]}"
  tmpfile="$(mktemp)"

  echo "==============================="
  echo "Service      : $svc"
  echo "Compose file : $COMPOSE_FILE"
  echo "Config path  : $config_source"
  echo "Output file  : $outfile"
  echo "==============================="
  echo

  docker run --rm \
    -v "$config_source:/data:ro" \
    --entrypoint sh \
    "$STBB_IMAGE" \
    -c "
set -eu
for sat in /data/storage/hashstore/*; do
  [ -d \"\$sat\" ] || continue
  satname=\$(basename \"\$sat\")

  for shard in s0 s1; do
    [ -d \"\$sat/\$shard/meta\" ] || continue
    tbl=\$(find \"\$sat/\$shard/meta\" -maxdepth 1 -type f -name \"hashtbl-*\" | head -1)
    [ -n \"\$tbl\" ] || continue

    echo \"============================================================\"
    echo \"NODE      : $svc\"
    echo \"SATELLITE : \$satname\"
    echo \"SHARD     : \$shard\"
    echo \"META FILE : \$tbl\"
    echo \"LOG DIR   : \$sat/\$shard\"
    echo \"============================================================\"
    stbb hashstore logs --meta-dir \"\$tbl\" --log-dir \"\$sat/\$shard\" 2>&1 | sed \"/^Not a log file:/d\"
    echo
  done
done
" > "$tmpfile"

  mv "$tmpfile" "$outfile"
  ln -sfn "$(basename "$outfile")" "$latest"

  if [ "$ALL_SELECTED" -eq 1 ]; then
    {
      echo "############################################################"
      echo "# SERVICE: $svc"
      echo "# GENERATED: $(date -Is)"
      echo "# OUTPUT FILE: $outfile"
      echo "############################################################"
      echo
      cat "$outfile"
      echo
    } >> "$COMBINED_OUTFILE"
  fi

  log "Finished scanning $svc"
  log "Report      : $outfile"
  log "Latest link : $latest"
  echo
done

if [ "$ALL_SELECTED" -eq 1 ]; then
  ln -sfn "$(basename "$COMBINED_OUTFILE")" "$COMBINED_LATEST"
  log "Combined report : $COMBINED_OUTFILE"
  log "Combined latest : $COMBINED_LATEST"
  echo
fi

# -------------------------------
# Restart previously running services at the end
# -------------------------------

if [ ${#RUNNING_SELECTED[@]} -gt 0 ]; then
  log "All scans finished. Restarting Storj node(s) that were running before the scan..."
  for svc in "${RUNNING_SELECTED[@]}"; do
    log "  -> starting $svc"
    compose_cmd start "$svc"
  done
  echo
fi

if [ "$WATCHTOWER_WAS_RUNNING" -eq 1 ]; then
  log "Restarting watchtower because it was running before the scan..."
  log "  -> starting $WATCHTOWER_SERVICE"
  compose_cmd start "$WATCHTOWER_SERVICE"
  echo
fi

log "All done."
