#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

# shellcheck source=/dev/null
source "${RUNNER_LIB:-$SCRIPT_DIR/../lib/common.sh}"

CANDIDATE="${1:?Release manifest path is required}"
OPERATION_MODE="${2:-deploy}"
SOURCE_RELEASE="${3:-}"

if [[ -z "$SOURCE_RELEASE" && -f "$ACTIVE_RELEASE" ]]; then
    SOURCE_RELEASE="$ACTIVE_RELEASE"
fi

graceful_stop_service() {
    local manifest="$1" service="$2" cid inspect_out status exit_code

    cid="$(app_compose "$manifest" ps -q "$service")" || return 1
    [[ -n "$cid" ]] || return 0

    info "Stopping $service..."
    app_compose "$manifest" stop "$service" || return 1

    inspect_out="$(docker_cmd inspect --format '{{.State.Status}}|{{.State.ExitCode}}' "$cid")" || return 1
    status="${inspect_out%%|*}"
    exit_code="${inspect_out#*|}"

    if [[ "$status" == "running" ]]; then
        warn "Service '$service' is still running after stop."
        return 1
    fi

    if [[ "$exit_code" == "137" ]]; then
        warn "Service '$service' was forcibly killed (SIGKILL / exit 137) after grace period expired."
        return 1
    fi

    return 0
}

check_queue_empty() {
    local manifest="$1" result

    info "Checking outstanding Redis queue jobs..."

    # shellcheck disable=SC2016
    result="$(app_compose "$manifest" run \
        --rm \
        -T \
        --no-deps \
        --pull never \
        --user 1000:1000 \
        php \
        php -r '
            require "vendor/autoload.php";
            $app = require "bootstrap/app.php";
            $app->make(\Illuminate\Contracts\Console\Kernel::class)->bootstrap();

            $defaultQueue = (string) config("queue.connections.redis.queue", "default");
            $queues = [$defaultQueue];

            $environments = config("horizon.environments", []);
            foreach ($environments as $supervisors) {
                if (!is_array($supervisors)) {
                    continue;
                }
                foreach ($supervisors as $supervisor) {
                    if (isset($supervisor["queue"])) {
                        foreach ((array) $supervisor["queue"] as $q) {
                            $queues[] = (string) $q;
                        }
                    }
                }
            }

            $queues = array_values(array_unique(array_filter($queues)));
            $connection = \Illuminate\Support\Facades\Queue::connection("redis");
            $total = 0;
            foreach ($queues as $q) {
                $total += (int) $connection->size($q);
            }
            echo $total;
        ')" || {
            warn "Unable to inspect Redis queue state."
            return 1
        }

    if [[ ! "$result" =~ ^[0-9]+$ ]]; then
        warn "Invalid queue inspection response: $result"
        return 1
    fi

    if [[ "$result" != "0" ]]; then
        warn "Outstanding Redis jobs ($result) remain in queue."
        return 10
    fi

    success "Redis queues are empty."
    return 0
}

php_image="$(manifest_get "$CANDIDATE" "PHP_IMAGE" "")"
webserver_image="$(manifest_get "$CANDIDATE" "WEBSERVER_IMAGE" "")"
release_commit="$(manifest_get "$CANDIDATE" "RELEASE_COMMIT" "")"

[[ "$release_commit" =~ ^[a-f0-9]{40}$ ]] \
    || fail "RELEASE_COMMIT must be a 40-character hex SHA in $CANDIDATE"
[[ -n "$php_image" ]] || fail "PHP_IMAGE is missing from $CANDIDATE"
[[ -n "$webserver_image" ]] || fail "WEBSERVER_IMAGE is missing from $CANDIDATE"

php_prefix="${php_image%-php@sha256:*}"
web_prefix="${webserver_image%-webserver@sha256:*}"
[[ "$php_prefix" == "$web_prefix" ]] \
    || fail "PHP and webserver image repositories do not match."

php_rev="$(docker_cmd image inspect "$php_image" --format '{{index .Config.Labels "org.opencontainers.image.revision"}}')"
web_rev="$(docker_cmd image inspect "$webserver_image" --format '{{index .Config.Labels "org.opencontainers.image.revision"}}')"

[[ "$php_rev" == "$release_commit" && "$web_rev" == "$release_commit" ]] \
    || fail "Image revisions ($php_rev, $web_rev) do not match RELEASE_COMMIT ($release_commit)."

info "Verified matching image revision: $release_commit"

if [[ -n "$SOURCE_RELEASE" && -f "$SOURCE_RELEASE" ]] \
    && has_profile "$SOURCE_RELEASE" "background" \
    && ! has_profile "$CANDIDATE" "background"
then
    info "Transition disables background processing; stopping job producers and workers sequentially before inspecting Redis queues..."

    stop_ok=1
    for svc in scheduler webserver php horizon; do
        if ! graceful_stop_service "$SOURCE_RELEASE" "$svc"; then
            stop_ok=0
            break
        fi
    done

    queue_rc=0
    if (( stop_ok == 1 )); then
        check_queue_empty "$SOURCE_RELEASE" || queue_rc=$?
    fi

    if (( stop_ok == 0 || queue_rc != 0 )); then
        if (( stop_ok == 0 )); then
            reason="graceful shutdown failed or timed out"
        elif (( queue_rc == 10 )); then
            reason="Redis queues contain outstanding jobs"
        else
            reason="Redis queue inspection failed"
        fi

        if [[ "$OPERATION_MODE" != "auto-rollback" ]]; then
            warn "Transition rejected ($reason); restoring original release..."
            if app_compose "$SOURCE_RELEASE" up -d --pull never --remove-orphans --wait --wait-timeout "$STARTUP_TIMEOUT" \
                && verify_stack_containers "$SOURCE_RELEASE" \
                && check_http_health
            then
                fail "Transition rejected ($reason); original release restored and verified."
            else
                fail "Transition rejected ($reason) and original release recovery failed. Manual intervention required."
            fi
        else
            fail "Automatic rollback rejected ($reason). Manual intervention required."
        fi
    fi
fi

if [[ "$OPERATION_MODE" == "deploy" ]]; then
    info "Running database migrations..."
    app_compose "$CANDIDATE" run --rm -T --no-deps --pull never --user 1000:1000 php php artisan migrate --force
    success "Database migrations completed."
else
    info "Skipping automatic database migrations ($OPERATION_MODE mode)."
fi
