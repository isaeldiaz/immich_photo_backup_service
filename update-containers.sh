#!/usr/bin/env bash
# update-containers.sh — pull newer images for the Immich stack, recreate the
# containers, and remove the images they replaced.
#
# Usage:
#   sudo ./update-containers.sh                  # pull, recreate changed services, prune replaced images
#   sudo ./update-containers.sh --dry-run        # pull and report what would change, touch nothing
#   sudo ./update-containers.sh --yes            # no confirmation prompt (for cron / unattended runs)
#   sudo ./update-containers.sh --no-prune       # keep the old images (easier rollback)
#   sudo ./update-containers.sh --service immich-server
#
# After an Immich image upgrade the ML model cache layout can change; if the
# machine-learning image was updated this script reminds you to run
# ./update-ml-models.sh --clean.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="$SCRIPT_DIR/docker-compose.yml"
COMPOSE=(docker compose -f "$COMPOSE_FILE")
SERVER_SERVICE="immich-server"
SERVER_CONTAINER="immich_server"
SERVER_PORT_INTERNAL=3001
READY_TIMEOUT=180          # seconds to wait for immich_server to answer /api/server/ping

DRY_RUN=false
ASSUME_YES=false
PRUNE=true
PRUNE_DANGLING=false
BACKUP_DB=false
FORCE=false
TARGET_SERVICES=()

usage() {
    cat <<EOF
Usage: sudo $(basename "$0") [OPTIONS]

Pull newer images for the Immich stack defined in docker-compose.yml, recreate
the affected containers, and delete the images those containers were using.

Only services whose image ID actually changed are recreated, so a run with no
upstream changes is a no-op.

OPTIONS:
  --service <name>   Limit the update to one compose service (repeatable).
                     Names: $("${COMPOSE[@]}" config --services 2>/dev/null | tr '\n' ' ')
  --dry-run          Pull images and report what would change, then stop. No
                     containers are recreated and no images are removed.
  --yes, -y          Skip the confirmation prompt (unattended / cron use).
  --no-prune         Do not remove the replaced images. Use when you may want to
                     roll back by re-tagging the previous image.
  --prune-dangling   In addition to the replaced images, run
                     'docker image prune -f' to clear every dangling image on
                     the host (not just this stack's).
  --backup-db        Dump the Immich database to ./backups/ before recreating
                     anything. Recommended when the postgres image changes.
  --force            Recreate the selected services even if their image did not
                     change.
  --help             Show this help message and exit.

EXAMPLES:
  # Normal monthly update:
  sudo $(basename "$0")

  # See what is available upstream without changing the running stack:
  sudo $(basename "$0") --dry-run

  # Careful upgrade with a database dump first:
  sudo $(basename "$0") --backup-db

  # Update only the machine learning container:
  sudo $(basename "$0") --service immich-machine-learning

  # Unattended, and clean every dangling image afterwards:
  sudo $(basename "$0") --yes --prune-dangling

NOTES:
  - Named volumes (pgdata, model-cache) and bind mounts are untouched; only
    containers and images are replaced.
  - Old images are removed by ID, one at a time. An image still referenced by
    another container is left in place (the removal is skipped, not forced).
  - If the machine-learning image changes, run './update-ml-models.sh --clean'
    afterwards to re-download models into the new cache layout.
EOF
}

# -- parse args --
while [[ $# -gt 0 ]]; do
    case "$1" in
        --service)        TARGET_SERVICES+=("$2"); shift 2 ;;
        --dry-run)        DRY_RUN=true; shift ;;
        --yes|-y)         ASSUME_YES=true; shift ;;
        --no-prune)       PRUNE=false; shift ;;
        --prune-dangling) PRUNE_DANGLING=true; shift ;;
        --backup-db)      BACKUP_DB=true; shift ;;
        --force)          FORCE=true; shift ;;
        --help)           usage; exit 0 ;;
        *) echo "Unknown option: $1"; echo "Run '$(basename "$0") --help' for usage."; exit 1 ;;
    esac
done

if [[ ! -f "$COMPOSE_FILE" ]]; then
    echo "ERROR: compose file not found: $COMPOSE_FILE"
    exit 1
fi

if ! docker compose version >/dev/null 2>&1; then
    echo "ERROR: 'docker compose' is not available."
    exit 1
fi

human_size() {
    # bytes -> human readable, no external deps
    python3 -c "
import sys
n = int(sys.argv[1])
for unit in ('B','KiB','MiB','GiB','TiB'):
    if n < 1024 or unit == 'TiB':
        print(f'{n:.1f} {unit}' if unit != 'B' else f'{n} B')
        break
    n /= 1024
" "$1" 2>/dev/null || echo "$1 bytes"
}

# -- work out which services to consider --
mapfile -t ALL_SERVICES < <("${COMPOSE[@]}" config --services 2>/dev/null)

if [[ ${#TARGET_SERVICES[@]} -gt 0 ]]; then
    for svc in "${TARGET_SERVICES[@]}"; do
        found=false
        for known in "${ALL_SERVICES[@]}"; do
            [[ "$svc" == "$known" ]] && found=true && break
        done
        if [[ "$found" != true ]]; then
            echo "ERROR: unknown service '$svc'. Known services: ${ALL_SERVICES[*]}"
            exit 1
        fi
    done
    SERVICES=("${TARGET_SERVICES[@]}")
else
    SERVICES=("${ALL_SERVICES[@]}")
fi

echo "Compose file: $COMPOSE_FILE"
echo "Services:     ${SERVICES[*]}"
echo ""

# -- snapshot the images the running containers use --
declare -A OLD_ID OLD_REF
echo "Current images:"
for svc in "${SERVICES[@]}"; do
    cid=$("${COMPOSE[@]}" ps -q "$svc" 2>/dev/null | head -1)
    if [[ -z "$cid" ]]; then
        echo "  $svc: (no container running)"
        continue
    fi
    OLD_REF[$svc]=$(docker inspect --format '{{.Config.Image}}' "$cid")
    OLD_ID[$svc]=$(docker inspect --format '{{.Image}}' "$cid")
    printf '  %-25s %s (%s)\n' "$svc" "${OLD_REF[$svc]}" "${OLD_ID[$svc]:7:12}"
done
echo ""

# -- pull --
echo "Pulling images..."
"${COMPOSE[@]}" pull "${SERVICES[@]}"
echo ""

# -- diff --
CHANGED=()
for svc in "${SERVICES[@]}"; do
    ref="${OLD_REF[$svc]:-}"
    if [[ -z "$ref" ]]; then
        CHANGED+=("$svc")        # not running -> 'up -d' will create it
        continue
    fi
    new_id=$(docker image inspect --format '{{.Id}}' "$ref" 2>/dev/null || true)
    if [[ -z "$new_id" ]]; then
        echo "WARN: could not inspect $ref after pull — skipping $svc"
        continue
    fi
    if [[ "$new_id" != "${OLD_ID[$svc]}" ]]; then
        CHANGED+=("$svc")
        printf '  UPDATED  %-25s %s -> %s\n' "$svc" "${OLD_ID[$svc]:7:12}" "${new_id:7:12}"
    else
        printf '  current  %-25s %s\n' "$svc" "${new_id:7:12}"
    fi
done
echo ""

if [[ ${#CHANGED[@]} -eq 0 ]]; then
    if [[ "$FORCE" == true ]]; then
        echo "No image changes, but --force given — recreating: ${SERVICES[*]}"
        CHANGED=("${SERVICES[@]}")
    else
        echo "All images are up to date. Nothing to do."
        exit 0
    fi
fi

ML_CHANGED=false
for svc in "${CHANGED[@]}"; do
    [[ "$svc" == "immich-machine-learning" ]] && ML_CHANGED=true
done

if [[ "$DRY_RUN" == true ]]; then
    echo "Dry run — would recreate: ${CHANGED[*]}"
    if [[ "$PRUNE" == true ]]; then
        echo "Dry run — would then remove the previous images of those services."
    fi
    exit 0
fi

# -- confirm --
if [[ "$ASSUME_YES" != true ]]; then
    echo "About to recreate: ${CHANGED[*]}"
    read -r -p "Continue? [y/N] " reply
    case "$reply" in
        y|Y|yes|YES) ;;
        *) echo "Aborted."; exit 1 ;;
    esac
    echo ""
fi

# -- optional database dump --
if [[ "$BACKUP_DB" == true ]]; then
    BACKUP_DIR="$SCRIPT_DIR/backups"
    mkdir -p "$BACKUP_DIR"
    STAMP=$(date +%Y%m%d-%H%M%S)
    BACKUP_FILE="$BACKUP_DIR/immich-db-$STAMP.sql.gz"
    echo "Dumping database to $BACKUP_FILE ..."
    DB_USER=$(docker exec immich_postgres printenv POSTGRES_USER 2>/dev/null || echo postgres)
    if docker exec immich_postgres pg_dumpall --clean --if-exists --username="$DB_USER" 2>/dev/null | gzip > "$BACKUP_FILE"; then
        echo "  wrote $(human_size "$(stat -c %s "$BACKUP_FILE")")"
    else
        rm -f "$BACKUP_FILE"
        echo "ERROR: database dump failed — aborting before touching the containers."
        exit 1
    fi
    echo ""
fi

# -- recreate --
echo "Recreating containers..."
"${COMPOSE[@]}" up -d "${CHANGED[@]}"
echo ""

# -- wait for the API --
wait_for_server() {
    local port host_port
    host_port=$("${COMPOSE[@]}" port "$SERVER_SERVICE" "$SERVER_PORT_INTERNAL" 2>/dev/null | tail -1)
    port="${host_port##*:}"
    port="${port:-2283}"

    echo "Waiting for Immich API on localhost:$port (timeout ${READY_TIMEOUT}s)..."
    local deadline=$((SECONDS + READY_TIMEOUT))
    while (( SECONDS < deadline )); do
        if curl -sf "http://localhost:$port/api/server/ping" >/dev/null 2>&1; then
            echo "Immich API is responding."
            return 0
        fi
        sleep 3
    done
    echo "WARN: Immich API did not respond within ${READY_TIMEOUT}s."
    echo "      Check logs:  docker compose -f $COMPOSE_FILE logs --tail 100 $SERVER_SERVICE"
    return 1
}

SERVER_OK=true
if docker inspect "$SERVER_CONTAINER" >/dev/null 2>&1; then
    wait_for_server || SERVER_OK=false
    echo ""
fi

echo "Container status:"
"${COMPOSE[@]}" ps
echo ""

if [[ "$SERVER_OK" != true ]]; then
    echo "Skipping image cleanup because the stack did not come up cleanly."
    echo "The previous images are still present, so you can roll back by pinning"
    echo "them in docker-compose.yml (docker images --digests) and re-running 'up -d'."
    exit 1
fi

# -- prune the images we replaced --
if [[ "$PRUNE" == true ]]; then
    echo "Removing replaced images..."
    reclaimed=0
    for svc in "${CHANGED[@]}"; do
        old="${OLD_ID[$svc]:-}"
        [[ -z "$old" ]] && continue

        cid=$("${COMPOSE[@]}" ps -q "$svc" 2>/dev/null | head -1)
        if [[ -n "$cid" ]] && [[ "$(docker inspect --format '{{.Image}}' "$cid")" == "$old" ]]; then
            echo "  $svc: still on the same image, nothing to remove"
            continue
        fi

        size=$(docker image inspect --format '{{.Size}}' "$old" 2>/dev/null || echo 0)
        if docker image rm "$old" >/dev/null 2>&1; then
            echo "  removed ${old:7:12} ($svc, $(human_size "$size"))"
            reclaimed=$((reclaimed + size))
        else
            echo "  kept    ${old:7:12} ($svc) — still referenced by another container or image"
        fi
    done
    echo "Reclaimed: $(human_size "$reclaimed")"
    echo ""
fi

if [[ "$PRUNE_DANGLING" == true ]]; then
    echo "Pruning dangling images..."
    docker image prune -f
    echo ""
fi

echo "Disk usage:"
docker system df
echo ""

if [[ "$ML_CHANGED" == true ]]; then
    echo "NOTE: the machine-learning image was updated. The model cache layout can"
    echo "      change between versions — refresh it with:"
    echo "        sudo $SCRIPT_DIR/update-ml-models.sh --clean"
    echo ""
fi

echo "Done. Updated: ${CHANGED[*]}"
