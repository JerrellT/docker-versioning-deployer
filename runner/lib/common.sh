#!/usr/bin/env bash

set -Eeuo pipefail

RUNNER_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
RUNNER_LIB="$RUNNER_DIR/lib/common.sh"

# DEPLOY_DIR can be provided via --dir (exported by entrypoints) or environment.
# When omitted, defaults to RUNNER_DIR for standalone/vendored layouts.
DEPLOY_DIR="${DEPLOY_DIR:-$RUNNER_DIR}"
DEPLOY_DIR="$(cd -- "$DEPLOY_DIR" && pwd -P)"

export RUNNER_DIR RUNNER_LIB DEPLOY_DIR

COMPOSE_FILE="$DEPLOY_DIR/compose.yml"
DATA_COMPOSE_FILE="$DEPLOY_DIR/compose.data.yml"
APP_ENV_FILE="$DEPLOY_DIR/shared/.env"
DEPLOY_ENV_FILE="$DEPLOY_DIR/deployment.env"

ACTIVE_RELEASE="$DEPLOY_DIR/release.env"
PREVIOUS_RELEASE="$DEPLOY_DIR/previous-release.env"
FAILED_RELEASE="$DEPLOY_DIR/failed-release.env"
LEGACY_PENDING_RELEASE="$DEPLOY_DIR/pending-release.env"
LOCK_FILE="$DEPLOY_DIR/.deploy.lock"
HOOKS_DIR="$DEPLOY_DIR/hooks"

HEALTH_ATTEMPTS="${HEALTH_ATTEMPTS:-15}"
HEALTH_INTERVAL="${HEALTH_INTERVAL:-2}"
STARTUP_TIMEOUT="${STARTUP_TIMEOUT:-120}"

PROJECT_ALLOWED_IMAGE_KEYS=""
PROJECT_ALLOWED_MANIFEST_KEYS=""
RESOLVED_COMPOSE_PROFILES=""
EXTRA_DOCKER_ENV_VARS=()

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
info() { log "INFO: $*"; }
success() { log "PASS: $*"; }
warn() { log "WARN: $*" >&2; }
fail() { log "ERROR: $*" >&2; exit 1; }
section() { printf '\n=== %s ===\n' "$*"; }

if [[ -x "$HOOKS_DIR/env.sh" ]]; then
    # shellcheck source=/dev/null
    source "$HOOKS_DIR/env.sh"
fi

docker_cmd() {
    sudo -H sh -c 'exec env -i HOME="$HOME" PATH="$PATH" docker "$@"' sh "$@"
}

acquire_lock() {
    local mode="${1:-exclusive}"
    exec 9>>"$LOCK_FILE"
    if [[ "$mode" == "shared" ]]; then
        flock -s -n 9 || fail "A deployment or rollback is in progress."
    else
        flock -x -n 9 || fail "Another deployment operation is in progress."
    fi
}

check_requirements() {
    local require_active="${1:-false}"
    local tool file hook

    for tool in sudo flock curl awk grep mktemp cmp python3; do
        command -v "$tool" >/dev/null 2>&1 || fail "Required command unavailable: $tool"
    done

    if [[ -e "$LEGACY_PENDING_RELEASE" ]]; then
        fail "Legacy pending-release.env detected ($LEGACY_PENDING_RELEASE). Reconcile unfinished deployment before proceeding."
    fi

    for file in "$COMPOSE_FILE" "$DEPLOY_ENV_FILE"; do
        [[ -f "$file" && -r "$file" ]] || fail "Missing or unreadable file: $file"
    done

    if [[ -e "$APP_ENV_FILE" && ! -r "$APP_ENV_FILE" ]]; then
        fail "Unreadable application env file: $APP_ENV_FILE"
    fi

    if [[ -d "$HOOKS_DIR" ]]; then
        for hook in env.sh pre-up.sh post-up.sh; do
            if [[ -e "$HOOKS_DIR/$hook" && ! -x "$HOOKS_DIR/$hook" ]]; then
                fail "Hook exists but is not executable: $HOOKS_DIR/$hook"
            fi
        done
    fi

    if [[ "$require_active" == "true" ]]; then
        [[ -f "$ACTIVE_RELEASE" && -r "$ACTIVE_RELEASE" ]] || fail "Active release manifest missing: $ACTIVE_RELEASE"
    fi

    docker_cmd info >/dev/null || fail "Docker daemon is unavailable."
    success "Deployment requirements satisfied."
}

manifest_get() {
    local file="$1" key="$2" default_val="${3:-}"
    local line found=0 val="$default_val"

    [[ -f "$file" && -r "$file" ]] || { printf '%s' "$default_val"; return 0; }

    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        if [[ "$line" =~ ^([A-Z0-9_]+)=(.*)$ && "${BASH_REMATCH[1]}" == "$key" ]]; then
            val="${BASH_REMATCH[2]}"
            found=1
        fi
    done < "$file"

    if (( found == 1 )); then
        printf '%s' "$val"
    else
        printf '%s' "$default_val"
    fi
}

prepare_release_env() {
    local release_file="$1"
    RESOLVED_COMPOSE_PROFILES=""
    EXTRA_DOCKER_ENV_VARS=()

    if declare -F project_prepare_env >/dev/null 2>&1; then
        project_prepare_env "$release_file"
    else
        RESOLVED_COMPOSE_PROFILES="$(manifest_get "$release_file" "COMPOSE_PROFILES" "")"
    fi
}

has_profile() {
    local release_file="$1" target="$2"
    prepare_release_env "$release_file"
    [[ ",${RESOLVED_COMPOSE_PROFILES}," == *",${target},"* ]]
}

data_compose() {
    local env_args=()
    [[ -f "$APP_ENV_FILE" ]] && env_args+=(--env-file "$APP_ENV_FILE")
    env_args+=(--env-file "$DEPLOY_ENV_FILE")

    docker_cmd compose \
        --project-directory "$DEPLOY_DIR" \
        -f "$DATA_COMPOSE_FILE" \
        "${env_args[@]}" \
        "$@"
}

app_compose_raw() {
    local release_file="$1" profiles="$2"
    shift 2

    local env_args=() profile_args=() extra_args=() var_name p
    prepare_release_env "$release_file"

    [[ -f "$APP_ENV_FILE" ]] && env_args+=(--env-file "$APP_ENV_FILE")
    env_args+=(--env-file "$DEPLOY_ENV_FILE" --env-file "$release_file")

    if [[ -n "$profiles" ]]; then
        local split_profiles=()
        IFS=',' read -r -a split_profiles <<< "$profiles"
        for p in "${split_profiles[@]}"; do
            [[ -n "$p" ]] && profile_args+=(--profile "$p")
        done
    fi

    if (( ${#EXTRA_DOCKER_ENV_VARS[@]} > 0 )); then
        for var_name in "${EXTRA_DOCKER_ENV_VARS[@]}"; do
            extra_args+=("${var_name}=${!var_name:-}")
        done
    fi

    sudo -H sh -c 'exec env -i HOME="$HOME" PATH="$PATH" "$@"' sh \
        ${extra_args[@]+"${extra_args[@]}"} \
        docker compose \
        --project-directory "$DEPLOY_DIR" \
        -f "$COMPOSE_FILE" \
        "${env_args[@]}" \
        ${profile_args[@]+"${profile_args[@]}"} \
        "$@"
}

app_compose() {
    local release_file="$1"
    shift
    prepare_release_env "$release_file"
    app_compose_raw "$release_file" "$RESOLVED_COMPOSE_PROFILES" "$@"
}

is_allowed_image_key() {
    local key="$1" allowed
    [[ -n "$PROJECT_ALLOWED_IMAGE_KEYS" ]] || return 0
    for allowed in $PROJECT_ALLOWED_IMAGE_KEYS; do
        [[ "$allowed" == "$key" ]] && return 0
    done
    return 1
}

is_allowed_project_key() {
    local key="$1" allowed
    for allowed in $PROJECT_ALLOWED_MANIFEST_KEYS; do
        [[ "$allowed" == "$key" ]] && return 0
    done
    return 1
}

validate_manifest() {
    local file="$1" line key value seen_key image_count=0
    local seen_keys=() seen_image_keys=()

    [[ -f "$file" && -r "$file" ]] || fail "Release manifest missing: $file"

    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        [[ "$line" =~ ^([A-Z0-9_]+)=(.+)$ ]] || fail "Invalid manifest line in $file: $line"
        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"

        for seen_key in ${seen_keys[@]+"${seen_keys[@]}"}; do
            [[ "$seen_key" == "$key" ]] && fail "Duplicate manifest key in $file: $key"
        done
        seen_keys+=("$key")

        if [[ "$key" == *_IMAGE ]]; then
            is_allowed_image_key "$key" \
                || fail "Disallowed image key in $file: $key"
            [[ "$value" =~ ^[a-z0-9./:_-]+@sha256:[a-f0-9]{64}$ ]] \
                || fail "Image $key must use an immutable @sha256 digest: $value"
            seen_image_keys+=("$key")
            ((image_count += 1))
        elif [[ "$key" == "RELEASE_COMMIT" ]]; then
            [[ "$value" =~ ^[a-f0-9]{40}$ ]] \
                || fail "Invalid RELEASE_COMMIT in $file: $value"
        elif [[ "$key" == "COMPOSE_PROFILES" ]]; then
            [[ "$value" =~ ^[a-z0-9_,-]*$ ]] \
                || fail "Invalid COMPOSE_PROFILES in $file: $value"
        elif is_allowed_project_key "$key"; then
            if declare -F project_validate_manifest_key >/dev/null 2>&1; then
                project_validate_manifest_key "$key" "$value"
            fi
        else
            fail "Disallowed manifest key in $file: $key"
        fi
    done < "$file"

    (( image_count > 0 )) || fail "Manifest $file contains no *_IMAGE entries."

    if [[ -n "$PROJECT_ALLOWED_IMAGE_KEYS" ]]; then
        local req_key seen_img found_req
        for req_key in $PROJECT_ALLOWED_IMAGE_KEYS; do
            found_req=0
            for seen_img in ${seen_image_keys[@]+"${seen_image_keys[@]}"}; do
                [[ "$seen_img" == "$req_key" ]] && { found_req=1; break; }
            done
            (( found_req == 1 )) || fail "Missing required image key in $file: $req_key"
        done
    fi

    prepare_release_env "$file"

    local resolved_images resolved_img resolved_count=0
    resolved_images="$(app_compose "$file" config --images)" \
        || fail "Unable to resolve Compose images for $file"

    while IFS= read -r resolved_img; do
        [[ -z "$resolved_img" ]] && continue
        [[ "$resolved_img" =~ ^.+@sha256:[a-f0-9]{64}$ ]] \
            || fail "Resolved Compose image is not pinned by @sha256 digest: $resolved_img"
        ((resolved_count += 1))
    done <<< "$resolved_images"

    (( resolved_count > 0 )) || fail "No resolved images found in Compose configuration."
}

verify_data_stack() {
    [[ -f "$DATA_COMPOSE_FILE" ]] || return 0

    local services svc cid inspect_out status health
    services="$(data_compose config --services)" || { warn "Unable to inspect data Compose configuration."; return 1; }
    [[ -n "$services" ]] || { warn "No services defined in $DATA_COMPOSE_FILE."; return 1; }

    for svc in $services; do
        cid="$(data_compose ps -q "$svc")" || return 1
        if [[ -z "$cid" ]]; then
            warn "Persistent service '$svc' is not running. Run ./provision.sh first."
            return 1
        fi

        inspect_out="$(docker_cmd inspect --format '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$cid")" || return 1
        status="${inspect_out%%|*}"
        health="${inspect_out#*|}"

        if [[ "$status" != "running" ]]; then
            warn "Persistent service '$svc' is not running (status: $status)."
            return 1
        fi
        if [[ "$health" != "none" && "$health" != "healthy" ]]; then
            warn "Persistent service '$svc' is unhealthy (health: $health)."
            return 1
        fi
    done

    success "Persistent data services are running and healthy."
}

pull_release_images() {
    local release_file="$1" mode="${2:-always}" line key value

    if [[ "$mode" == "missing" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
            if [[ "$line" =~ ^([A-Z0-9_]+_IMAGE)=(.+)$ ]]; then
                key="${BASH_REMATCH[1]}"
                value="${BASH_REMATCH[2]}"
                if ! docker_cmd image inspect "$value" >/dev/null 2>&1; then
                    info "Pulling missing image $key..."
                    docker_cmd pull "$value"
                fi
            fi
        done < "$release_file"
    else
        info "Pulling release images..."
        app_compose "$release_file" pull
    fi
}

stop_disabled_profile_services() {
    local release_file="$1" all_services active_services svc active is_active
    all_services="$(app_compose_raw "$release_file" "*" config --services)" || return 1
    active_services="$(app_compose "$release_file" config --services)" || return 1

    for svc in $all_services; do
        is_active=0
        for active in $active_services; do
            [[ "$svc" == "$active" ]] && { is_active=1; break; }
        done
        if (( is_active == 0 )); then
            app_compose_raw "$release_file" "*" rm -f -s "$svc" || return 1
        fi
    done
}

extract_service_image() {
    local target_svc="$1"
    python3 -c '
import json, sys
data = json.load(sys.stdin)
svc = data.get("services", {}).get(sys.argv[1], {})
print(svc.get("image", ""))
' "$target_svc"
}

verify_stack_containers() {
    local release_file="$1" require_healthy="${2:-true}"
    local compose_json all_services active_services svc active is_active
    local cid expected_image expected_image_id inspect_out status health rest actual_image_id actual_config_image

    compose_json="$(app_compose "$release_file" config --format json)" || return 1
    all_services="$(app_compose_raw "$release_file" "*" config --services)" || return 1
    active_services="$(app_compose "$release_file" config --services)" || return 1

    for svc in $all_services; do
        is_active=0
        for active in $active_services; do
            [[ "$svc" == "$active" ]] && { is_active=1; break; }
        done
        if (( is_active == 0 )); then
            cid="$(app_compose_raw "$release_file" "*" ps -a -q "$svc")" || return 1
            if [[ -n "$cid" ]]; then
                warn "Disabled profile service '$svc' still has a container present."
                return 1
            fi
        fi
    done

    for svc in $active_services; do
        cid="$(app_compose "$release_file" ps -a -q "$svc")" || return 1
        if [[ -z "$cid" ]]; then
            warn "Missing container for active service '$svc'."
            return 1
        fi
        if [[ "$cid" == *$'\n'* ]]; then
            warn "Multiple containers found for service '$svc'; scaled services are unsupported."
            return 1
        fi

        expected_image="$(printf '%s\n' "$compose_json" | extract_service_image "$svc")" || return 1
        if [[ -z "$expected_image" ]]; then
            warn "Unable to determine expected image for service '$svc'."
            return 1
        fi
        expected_image_id="$(docker_cmd image inspect --format '{{.Id}}' "$expected_image" 2>/dev/null || true)"
        if [[ -z "$expected_image_id" ]]; then
            warn "Expected image is not present locally for service '$svc': $expected_image"
            return 1
        fi

        inspect_out="$(docker_cmd inspect --format '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}|{{.Image}}|{{.Config.Image}}' "$cid" 2>/dev/null || true)"
        [[ -n "$inspect_out" ]] || { warn "Unable to inspect container for service '$svc'."; return 1; }

        status="${inspect_out%%|*}"; rest="${inspect_out#*|}"
        health="${rest%%|*}"; rest="${rest#*|}"
        actual_image_id="${rest%%|*}"
        actual_config_image="${rest#*|}"

        if [[ "$actual_image_id" != "$expected_image_id" || "$actual_config_image" != "$expected_image" ]]; then
            warn "Service '$svc' image mismatch (running: $actual_config_image, expected: $expected_image)."
            return 1
        fi

        if [[ "$require_healthy" == "true" ]]; then
            if [[ "$status" != "running" ]]; then
                warn "Service '$svc' is not running (status: $status)."
                return 1
            fi
            if [[ "$health" != "none" && "$health" != "healthy" ]]; then
                warn "Service '$svc' is not healthy (health: $health)."
                return 1
            fi
        fi
    done

    if [[ "$require_healthy" == "true" ]]; then
        success "All active containers match release manifest and are healthy."
    else
        success "Active container images match release manifest."
    fi
}

check_http_health() {
    local url bind_addr port health_path attempt status_code
    url="$(manifest_get "$DEPLOY_ENV_FILE" "HEALTHCHECK_URL" "")"

    if [[ -z "$url" ]]; then
        port="$(manifest_get "$DEPLOY_ENV_FILE" "HTTP_PORT" "")"
        [[ -n "$port" ]] || { info "No HTTP_PORT or HEALTHCHECK_URL configured; skipping HTTP check."; return 0; }
        bind_addr="$(manifest_get "$DEPLOY_ENV_FILE" "HTTP_BIND_ADDRESS" "127.0.0.1")"
        health_path="$(manifest_get "$DEPLOY_ENV_FILE" "HTTP_HEALTH_PATH" "/up")"
        [[ "$health_path" == /* ]] || health_path="/${health_path}"
        url="http://${bind_addr}:${port}${health_path}"
    fi

    info "Checking HTTP health at $url (expecting HTTP 200)..."
    for (( attempt = 1; attempt <= HEALTH_ATTEMPTS; attempt++ )); do
        status_code="$(curl -sS -o /dev/null --noproxy '*' --connect-timeout 5 --max-time 10 -w '%{http_code}' "$url" || true)"
        if [[ "$status_code" == "200" ]]; then
            success "HTTP health check passed (HTTP 200 at $url)."
            return 0
        fi
        (( attempt < HEALTH_ATTEMPTS )) && sleep "$HEALTH_INTERVAL"
    done

    warn "HTTP health check failed after $HEALTH_ATTEMPTS attempts ($url, last status: ${status_code:-none})."
    return 1
}

run_hook() {
    local hook_name="$1" release_file="$2" operation_mode="$3" source_file="${4:-}"
    local hook_path="$HOOKS_DIR/${hook_name}.sh"

    if [[ -e "$hook_path" ]]; then
        [[ -x "$hook_path" ]] || fail "Hook exists but is not executable: $hook_path"
        info "Running hook: $hook_name ($operation_mode)"
        DEPLOY_DIR="$DEPLOY_DIR" RUNNER_LIB="$RUNNER_LIB" \
            "$hook_path" "$release_file" "$operation_mode" "$source_file"
    fi
}

atomic_copy() {
    local source="$1" destination="$2" temp
    temp="$(mktemp "$DEPLOY_DIR/.release-tmp.XXXXXX")" || return 1
    if ! cp -- "$source" "$temp" || ! chmod 640 "$temp" || ! mv -f -- "$temp" "$destination"; then
        rm -f -- "$temp"
        return 1
    fi
}

switch_release() {
    local candidate_file="$1" operation_name="$2" operation_mode="$3" pull_mode="${4:-always}"
    local source_release=""

    [[ ! -e "$FAILED_RELEASE" ]] \
        || fail "Unresolved failed deployment marker present ($FAILED_RELEASE). Inspect ./status.sh, reconcile state, and remove $FAILED_RELEASE before retrying."

    validate_manifest "$candidate_file"
    if [[ -f "$ACTIVE_RELEASE" ]]; then
        validate_manifest "$ACTIVE_RELEASE"
        source_release="$ACTIVE_RELEASE"
    fi

    verify_data_stack || fail "Persistent data infrastructure is not ready."

    if [[ "$operation_mode" == "deploy" && -f "$ACTIVE_RELEASE" ]]; then
        if ! verify_stack_containers "$ACTIVE_RELEASE" >/dev/null 2>&1 \
            || ! check_http_health >/dev/null 2>&1
        then
            fail "Active deployment is currently inconsistent or unhealthy. Run ./status.sh and reconcile before deploying a new release."
        fi
        if cmp -s -- "$candidate_file" "$ACTIVE_RELEASE"; then
            success "Candidate release is already active and healthy; skipping container replacement."
            return 0
        fi
    elif [[ "$operation_mode" == "rollback" && -f "$ACTIVE_RELEASE" ]]; then
        if ! verify_stack_containers "$ACTIVE_RELEASE" false >/dev/null 2>&1; then
            fail "Running container images do not match active release manifest ($ACTIVE_RELEASE). Reconcile runtime state before rolling back."
        fi
    fi

    pull_release_images "$candidate_file" "$pull_mode"

    atomic_copy "$candidate_file" "$FAILED_RELEASE" \
        || fail "Unable to record candidate deployment marker: $FAILED_RELEASE"

    if ! run_hook pre-up "$candidate_file" "$operation_mode" "$source_release"; then
        fail "$operation_name failed during pre-up hook (candidate saved to $FAILED_RELEASE)."
    fi

    info "Activating application containers..."
    if ! (
        stop_disabled_profile_services "$candidate_file" \
        && app_compose "$candidate_file" up -d --pull never --remove-orphans --wait --wait-timeout "$STARTUP_TIMEOUT" \
        && verify_stack_containers "$candidate_file" \
        && check_http_health \
        && run_hook post-up "$candidate_file" "$operation_mode" "$source_release"
    ); then
        warn "$operation_name failed during activation or verification (candidate saved to $FAILED_RELEASE)."

        if [[ "$operation_mode" == "deploy" && -f "$ACTIVE_RELEASE" ]]; then
            warn "Attempting automatic rollback to previously active release..."
            if (
                run_hook pre-up "$ACTIVE_RELEASE" "auto-rollback" "$candidate_file" \
                && stop_disabled_profile_services "$ACTIVE_RELEASE" \
                && app_compose "$ACTIVE_RELEASE" up -d --pull never --remove-orphans --wait --wait-timeout "$STARTUP_TIMEOUT" \
                && verify_stack_containers "$ACTIVE_RELEASE" \
                && check_http_health \
                && run_hook post-up "$ACTIVE_RELEASE" "auto-rollback" "$candidate_file"
            ); then
                warn "$operation_name failed. Previous release restored and verified."
            else
                warn "$operation_name failed. Automatic rollback also failed. Manual intervention required."
            fi
        fi

        fail "$operation_name failed."
    fi

    if [[ -f "$ACTIVE_RELEASE" ]] && ! cmp -s -- "$candidate_file" "$ACTIVE_RELEASE"; then
        atomic_copy "$ACTIVE_RELEASE" "$PREVIOUS_RELEASE"
    fi
    atomic_copy "$candidate_file" "$ACTIVE_RELEASE"
    rm -f -- "$FAILED_RELEASE"

    success "$operation_name succeeded ($(manifest_get "$ACTIVE_RELEASE" "RELEASE_COMMIT" "unknown"))."
}
