#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

usage() {
    echo "Usage: $0 [--dir <deploy-dir>]"
    echo
    echo "Restore the previous recorded application release."
    echo "Database migrations are never automatically reversed."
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

section "APPLICATION ROLLBACK"

check_requirements true
acquire_lock exclusive

[[ -f "$PREVIOUS_RELEASE" && -r "$PREVIOUS_RELEASE" ]] \
    || fail "No previous release recorded."

TEMP_MANIFEST="$(mktemp "$DEPLOY_DIR/.release-tmp.XXXXXX")"
trap 'rm -f -- "$TEMP_MANIFEST"' EXIT
cp -- "$PREVIOUS_RELEASE" "$TEMP_MANIFEST"

switch_release "$TEMP_MANIFEST" "Rollback" "rollback" "missing"
