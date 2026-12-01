#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

usage() {
    echo "Usage: $0 [--dir <deploy-dir>] <release-manifest>"
    echo
    echo "Deploy an immutable container release using Docker Compose."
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
        --)
            shift
            break
            ;;
        -*)
            usage
            exit 1
            ;;
        *)
            break
            ;;
    esac
done

[[ "$#" -eq 1 ]] || { usage; exit 1; }

# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

CANDIDATE="$1"

section "APPLICATION DEPLOYMENT"

check_requirements false
acquire_lock exclusive

[[ -f "$CANDIDATE" && -r "$CANDIDATE" ]] || fail "Release manifest not found: $CANDIDATE"

TEMP_MANIFEST="$(mktemp "$DEPLOY_DIR/.release-tmp.XXXXXX")"
trap 'rm -f -- "$TEMP_MANIFEST"' EXIT
cp -- "$CANDIDATE" "$TEMP_MANIFEST"

switch_release "$TEMP_MANIFEST" "Deployment" "deploy" "always"
