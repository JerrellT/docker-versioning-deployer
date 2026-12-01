#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

usage() {
    echo "Usage: $0 [--dir <deploy-dir>] <--create | --existing>"
    echo
    echo "Provision persistent data infrastructure and start data services."
    echo "  --create    Create missing external network and volumes (fresh installation)."
    echo "  --existing  Require external network and volumes to already exist (migration)."
}

mode=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dir)
            [[ $# -ge 2 ]] || { usage; exit 1; }
            export DEPLOY_DIR="$2"
            shift 2
            ;;
        --create|--existing)
            [[ -z "$mode" ]] || { usage; exit 1; }
            mode="$1"
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            usage
            exit 1
            ;;
    esac
done

[[ -n "$mode" ]] || { usage; exit 1; }

# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

section "PROVISION DATA INFRASTRUCTURE ($mode)"

check_requirements false
acquire_lock exclusive

[[ -f "$DATA_COMPOSE_FILE" && -r "$DATA_COMPOSE_FILE" ]] \
    || fail "Data Compose file not found: $DATA_COMPOSE_FILE"
[[ -f "$APP_ENV_FILE" && -r "$APP_ENV_FILE" ]] \
    || fail "Application env file required for database credentials: $APP_ENV_FILE"

deployment_name="$(manifest_get "$DEPLOY_ENV_FILE" "DEPLOYMENT_NAME" "")"
[[ -n "$deployment_name" ]] || fail "DEPLOYMENT_NAME is required in $DEPLOY_ENV_FILE"

network_name="${deployment_name}_internal"
if ! docker_cmd network inspect "$network_name" >/dev/null 2>&1; then
    if [[ "$mode" == "--create" ]]; then
        info "Creating external network: $network_name"
        docker_cmd network create --driver bridge "$network_name" >/dev/null
    else
        fail "Expected external network is missing: $network_name"
    fi
else
    info "External network already exists: $network_name"
fi

volumes=("${deployment_name}_postgres_data" "${deployment_name}_redis_data")

for volume_name in "${volumes[@]}"; do
    if ! docker_cmd volume inspect "$volume_name" >/dev/null 2>&1; then
        if [[ "$mode" == "--create" ]]; then
            info "Creating external volume: $volume_name"
            docker_cmd volume create "$volume_name" >/dev/null
        else
            fail "Expected persistent volume is missing: $volume_name"
        fi
    else
        info "External volume already exists: $volume_name"
    fi
done

expected_project="${deployment_name}-data"

for volume_name in "${volumes[@]}"; do
    attached="$(docker_cmd ps -a --filter "volume=${volume_name}" --format '{{.Names}}|{{.Label "com.docker.compose.project"}}')"
    while IFS= read -r entry; do
        [[ -z "$entry" ]] && continue
        cname="${entry%%|*}"
        cproj="${entry#*|}"
        if [[ "$cproj" != "$expected_project" ]]; then
            fail "Volume '$volume_name' is attached to container '$cname' (Compose project: '${cproj:-none}', expected: '$expected_project'). Stop and remove legacy containers before running provision.sh."
        fi
    done <<< "$attached"
done

info "Starting persistent data services..."
data_compose up -d --wait --wait-timeout "$STARTUP_TIMEOUT"

verify_data_stack || fail "Persistent data stack verification failed."
success "Data infrastructure provisioned."
