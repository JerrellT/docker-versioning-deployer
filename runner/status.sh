#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

usage() {
    echo "Usage: $0 [--dir <deploy-dir>]"
    echo
    echo "Inspect deployment configuration, active/previous releases, container health, and HTTP status."
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dir)
            [[ $# -ge 2 ]] || { usage; exit 1; }
            export DEPLOY_DIR="$2"
            shift 2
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

# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

section "DEPLOYMENT STATUS"

check_requirements true
acquire_lock shared

FAILED=0

echo "Directory: $DEPLOY_DIR"

section "INFRASTRUCTURE CONFIGURATION"
cat "$DEPLOY_ENV_FILE"

section "ACTIVE RELEASE"
cat "$ACTIVE_RELEASE"

section "PREVIOUS RELEASE"
if [[ -f "$PREVIOUS_RELEASE" ]]; then
    cat "$PREVIOUS_RELEASE"
else
    echo "No previous release recorded."
fi

if [[ -f "$FAILED_RELEASE" ]]; then
    section "LAST FAILED CANDIDATE"
    warn "Failed candidate manifest present: $FAILED_RELEASE"
    cat "$FAILED_RELEASE"
    FAILED=1
fi

if [[ -f "$DATA_COMPOSE_FILE" ]]; then
    section "DATA STACK STATUS"
    data_compose ps || FAILED=1
    verify_data_stack || FAILED=1
fi

section "APPLICATION STACK STATUS"
app_compose "$ACTIVE_RELEASE" ps || FAILED=1
verify_stack_containers "$ACTIVE_RELEASE" || FAILED=1

section "HTTP HEALTH"
if ! check_http_health; then
    FAILED=1
fi

section "RESULT"
if (( FAILED == 0 )); then
    success "Deployment is healthy."
else
    fail "Deployment requires attention."
fi
