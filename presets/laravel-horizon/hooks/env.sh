#!/usr/bin/env bash

# Laravel + Horizon preset manifest keys and runtime environment resolution.

# shellcheck disable=SC2034
PROJECT_ALLOWED_IMAGE_KEYS="PHP_IMAGE WEBSERVER_IMAGE"
# shellcheck disable=SC2034
PROJECT_ALLOWED_MANIFEST_KEYS="RELEASE_BACKGROUND_ENABLED RELEASE_QUEUE_CONNECTION"

project_validate_manifest_key() {
    local key="$1" value="$2"

    case "$key" in
        RELEASE_BACKGROUND_ENABLED)
            [[ "$value" =~ ^(true|false)$ ]] \
                || fail "Invalid RELEASE_BACKGROUND_ENABLED value: $value"
            ;;
        RELEASE_QUEUE_CONNECTION)
            [[ "$value" =~ ^(redis|sync)$ ]] \
                || fail "Invalid RELEASE_QUEUE_CONNECTION value: $value"
            ;;
    esac
}

project_prepare_env() {
    local release_file="$1"
    local profiles bg_enabled queue_conn

    profiles="$(manifest_get "$release_file" "COMPOSE_PROFILES" "")"
    bg_enabled="$(manifest_get "$release_file" "RELEASE_BACKGROUND_ENABLED" "")"
    queue_conn="$(manifest_get "$release_file" "RELEASE_QUEUE_CONNECTION" "")"

    if [[ -n "$bg_enabled" ]]; then
        if [[ "$bg_enabled" == "false" && ",${profiles}," == *",background,"* ]]; then
            fail "Conflicting manifest capabilities: RELEASE_BACKGROUND_ENABLED=false with COMPOSE_PROFILES=$profiles"
        fi
        if [[ "$bg_enabled" == "true" && -n "$profiles" && ",${profiles}," != *",background,"* ]]; then
            fail "Conflicting manifest capabilities: RELEASE_BACKGROUND_ENABLED=true without background in COMPOSE_PROFILES ($profiles)"
        fi
    fi

    if [[ -n "$profiles" ]]; then
        RESOLVED_COMPOSE_PROFILES="$profiles"
    elif [[ "$bg_enabled" == "true" ]]; then
        RESOLVED_COMPOSE_PROFILES="background"
    else
        RESOLVED_COMPOSE_PROFILES=""
    fi

    if [[ -n "$queue_conn" ]]; then
        if [[ "$queue_conn" == "redis" && ",${RESOLVED_COMPOSE_PROFILES}," != *",background,"* ]]; then
            fail "Conflicting manifest: RELEASE_QUEUE_CONNECTION=redis requires background profile."
        fi
        if [[ "$queue_conn" == "sync" && ",${RESOLVED_COMPOSE_PROFILES}," == *",background,"* ]]; then
            fail "Conflicting manifest: RELEASE_QUEUE_CONNECTION=sync conflicts with background profile."
        fi
    elif [[ ",${RESOLVED_COMPOSE_PROFILES}," == *",background,"* ]]; then
        queue_conn="redis"
    else
        queue_conn="sync"
    fi

    export RELEASE_QUEUE_CONNECTION="$queue_conn"
    # shellcheck disable=SC2034
    EXTRA_DOCKER_ENV_VARS=("RELEASE_QUEUE_CONNECTION")
}
