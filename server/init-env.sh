#!/usr/bin/env bash

# Bootstrap an environment deployment directory (e.g. /opt/my-app/staging)
# wired to a versioned docker-versioning-deployer runner installation.

set -Eeuo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"

usage() {
    cat <<EOF
Usage: $0 --dir <target-dir> --name <deployment-name> --port <http-port> [--preset laravel-horizon] [--bind 127.0.0.1]

Example:
  $0 --dir /opt/pos-sys/staging --name pos-sys-staging --port 18081 --preset laravel-horizon
EOF
}

TARGET_DIR=""
DEPLOYMENT_NAME=""
HTTP_PORT=""
HTTP_BIND="127.0.0.1"
PRESET="laravel-horizon"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dir) TARGET_DIR="$2"; shift 2 ;;
        --name) DEPLOYMENT_NAME="$2"; shift 2 ;;
        --port) HTTP_PORT="$2"; shift 2 ;;
        --bind) HTTP_BIND="$2"; shift 2 ;;
        --preset) PRESET="$2"; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) usage; exit 1 ;;
    esac
done

[[ -n "$TARGET_DIR" && -n "$DEPLOYMENT_NAME" && -n "$HTTP_PORT" ]] || { usage; exit 1; }

PRESET_DIR="$REPO_DIR/presets/$PRESET"
RUNNER_DIR="$REPO_DIR/runner"

[[ -d "$PRESET_DIR" ]] || { echo "ERROR: Unknown preset: $PRESET" >&2; exit 1; }
[[ -d "$RUNNER_DIR" ]] || { echo "ERROR: Runner directory not found: $RUNNER_DIR" >&2; exit 1; }

mkdir -p "$TARGET_DIR"/{hooks,releases,shared/storage/{app/private,app/public,framework/{cache/data,sessions,views},logs}}

cp -n "$PRESET_DIR/compose.yml" "$TARGET_DIR/compose.yml"
cp -n "$PRESET_DIR/compose.data.yml" "$TARGET_DIR/compose.data.yml"
cp -n "$PRESET_DIR/hooks/"*.sh "$TARGET_DIR/hooks/"
chmod +x "$TARGET_DIR/hooks/"*.sh

if [[ ! -f "$TARGET_DIR/deployment.env" ]]; then
    cat > "$TARGET_DIR/deployment.env" <<EOF
DEPLOYMENT_NAME=$DEPLOYMENT_NAME
HTTP_BIND_ADDRESS=$HTTP_BIND
HTTP_PORT=$HTTP_PORT
HTTP_HEALTH_PATH=/up
POSTGRES_IMAGE=postgres:16-alpine
REDIS_IMAGE=redis:7-alpine
EOF
    chmod 640 "$TARGET_DIR/deployment.env"
fi

# Generate thin executable shims pinned to this runner installation.
for cmd in provision deploy rollback status; do
    cat > "$TARGET_DIR/${cmd}.sh" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail
SCRIPT_DIR="\$(cd -- "\$(dirname -- "\${BASH_SOURCE[0]}")" && pwd -P)"
exec "$RUNNER_DIR/${cmd}.sh" --dir "\$SCRIPT_DIR" "\$@"
EOF
    chmod +x "$TARGET_DIR/${cmd}.sh"
done

echo "Initialized deployment directory: $TARGET_DIR"
echo "Runner path: $RUNNER_DIR"
echo "Next steps:"
echo "  1. Create $TARGET_DIR/shared/.env (chmod 640)"
echo "  2. Set ownership on $TARGET_DIR/shared/storage (e.g. chown -R 1000:1000)"
echo "  3. Run: cd $TARGET_DIR && ./provision.sh --create"
