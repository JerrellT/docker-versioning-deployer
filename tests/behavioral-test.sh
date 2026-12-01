#!/usr/bin/env bash

set -Eeuo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TEST_ROOT"' EXIT

PASSED=0
FAILED=0

COMMIT_D="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
COMMIT_E="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
COMMIT_E2="cccccccccccccccccccccccccccccccccccccccc"
COMMIT_F="dddddddddddddddddddddddddddddddddddddddd"

IMG_PHP_D="ghcr.io/example/app-php@sha256:1111111111111111111111111111111111111111111111111111111111111111"
IMG_WEB_D="ghcr.io/example/app-webserver@sha256:2222222222222222222222222222222222222222222222222222222222222222"
IMG_PHP_E="ghcr.io/example/app-php@sha256:3333333333333333333333333333333333333333333333333333333333333333"
IMG_WEB_E="ghcr.io/example/app-webserver@sha256:4444444444444444444444444444444444444444444444444444444444444444"
IMG_PHP_E2="ghcr.io/example/app-php@sha256:5555555555555555555555555555555555555555555555555555555555555555"
IMG_WEB_E2="ghcr.io/example/app-webserver@sha256:6666666666666666666666666666666666666666666666666666666666666666"
IMG_PHP_F="ghcr.io/example/app-php@sha256:7777777777777777777777777777777777777777777777777777777777777777"
IMG_WEB_F="ghcr.io/example/app-webserver@sha256:8888888888888888888888888888888888888888888888888888888888888888"

install_mocks() {
    local bin_dir="$TEST_ROOT/bin"
    local state_file="$TEST_ROOT/state/state.json"
    local log_file="$TEST_ROOT/state/commands.log"

    mkdir -p "$bin_dir" "$TEST_ROOT/state"

    cat > "$bin_dir/sudo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
while [[ $# -gt 0 ]]; do
    case "$1" in
        -H) shift ;;
        --) shift; break ;;
        -*) echo "Mock sudo: unsupported flag $1" >&2; exit 1 ;;
        *) break ;;
    esac
done
exec "$@"
EOF

    if ! command -v flock >/dev/null 2>&1; then
        cat > "$bin_dir/flock" <<'EOF'
#!/usr/bin/env python3
import fcntl
import sys

mode = None
nonblock = False
fd_num = None

for arg in sys.argv[1:]:
    if arg == "-s":
        mode = fcntl.LOCK_SH
    elif arg == "-x":
        mode = fcntl.LOCK_EX
    elif arg == "-n":
        nonblock = True
    elif arg.isdigit():
        fd_num = int(arg)
    else:
        sys.stderr.write(f"Mock flock: unsupported arg {arg}\n")
        sys.exit(1)

if mode is None or fd_num is None:
    sys.stderr.write("Mock flock: missing mode or fd\n")
    sys.exit(1)

flags = mode | (fcntl.LOCK_NB if nonblock else 0)
try:
    fcntl.flock(fd_num, flags)
except BlockingIOError:
    sys.exit(1)
EOF
        chmod +x "$bin_dir/flock"
    fi

    cat > "$bin_dir/curl" <<EOF
#!/usr/bin/env python3
import json
import sys

STATE_FILE = "$state_file"
args = sys.argv[1:]
noproxy = None
has_connect_to = False
has_max_time = False
write_fmt = None
url = None

i = 0
while i < len(args):
    a = args[i]
    if a in ("-sS", "-s", "-S"):
        i += 1
    elif a in ("-o", "--noproxy", "--connect-timeout", "--max-time", "-w"):
        if i + 1 >= len(args):
            sys.exit(2)
        val = args[i + 1]
        if a == "--noproxy":
            noproxy = val
        elif a == "--connect-timeout":
            has_connect_to = True
        elif a == "--max-time":
            has_max_time = True
        elif a == "-w":
            write_fmt = val
        i += 2
    elif a.startswith("-"):
        sys.stderr.write(f"Mock curl: unsupported flag {a}\n")
        sys.exit(2)
    else:
        url = a
        i += 1

if noproxy != "*" or not has_connect_to or not has_max_time or not url:
    sys.stderr.write("Mock curl: missing expected safety flags or url\n")
    sys.exit(2)

with open(STATE_FILE) as f:
    state = json.load(f)

code = str(state.get("http_status", 200))
if write_fmt == "%{http_code}":
    sys.stdout.write(code)
sys.exit(0)
EOF

    cat > "$bin_dir/docker" <<EOF
#!/usr/bin/env python3
import fcntl
import json
import os
import sys
import time

STATE_FILE = "$state_file"
LOG_FILE = "$log_file"
LOCK_FILE = "$state_file.lock"

def with_state(mutator):
    with open(LOCK_FILE, "a+") as lf:
        fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
        with open(STATE_FILE, "r") as f:
            state = json.load(f)
        res = mutator(state)
        tmp = STATE_FILE + ".tmp"
        with open(tmp, "w") as f:
            json.dump(state, f, indent=2)
        os.replace(tmp, STATE_FILE)
        return res

def read_state():
    with open(LOCK_FILE, "a+") as lf:
        fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
        with open(STATE_FILE, "r") as f:
            return json.load(f)

def log_cmd(argv):
    with open(LOG_FILE, "a") as f:
        f.write("docker " + " ".join(argv) + "\n")

def parse_env_file(path, env_map):
    if not os.path.isfile(path):
        return
    with open(path) as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            env_map[k] = v

def resolve_compose_env(env_files):
    env_map = {}
    for ef in env_files:
        parse_env_file(ef, env_map)
    for k in ("RELEASE_QUEUE_CONNECTION", "DEPLOYMENT_NAME"):
        if k in os.environ:
            env_map[k] = os.environ[k]
    return env_map

def compose_services(compose_file, profiles, env_map):
    name = os.path.basename(compose_file)
    deploy_name = env_map.get("DEPLOYMENT_NAME", "")
    if name == "compose.data.yml":
        return f"{deploy_name}-data", {
            "postgres": {
                "image": env_map.get("POSTGRES_IMAGE", "postgres:16-alpine"),
                "health_enabled": True,
                "volumes": [f"{deploy_name}_postgres_data"],
                "queue_default": "",
            },
            "redis": {
                "image": env_map.get("REDIS_IMAGE", "redis:7-alpine"),
                "health_enabled": True,
                "volumes": [f"{deploy_name}_redis_data"],
                "queue_default": "",
            },
        }
    elif name == "compose.yml":
        svcs = {
            "php": {
                "image": env_map["PHP_IMAGE"],
                "health_enabled": True,
                "volumes": [],
                "queue_default": env_map.get("RELEASE_QUEUE_CONNECTION", "sync"),
            },
            "webserver": {
                "image": env_map["WEBSERVER_IMAGE"],
                "health_enabled": False,
                "volumes": [],
                "queue_default": "",
            },
        }
        if "*" in profiles or "background" in profiles:
            svcs["horizon"] = {
                "image": env_map["PHP_IMAGE"],
                "health_enabled": True,
                "volumes": [],
                "queue_default": env_map.get("RELEASE_QUEUE_CONNECTION", "sync"),
            }
            svcs["scheduler"] = {
                "image": env_map["PHP_IMAGE"],
                "health_enabled": False,
                "volumes": [],
                "queue_default": env_map.get("RELEASE_QUEUE_CONNECTION", "sync"),
            }
        return deploy_name, svcs
    else:
        sys.stderr.write(f"Mock docker compose: unknown file {compose_file}\n")
        sys.exit(1)

def handle_compose(args):
    env_files = []
    profiles = []
    compose_file = None
    i = 0
    while i < len(args):
        a = args[i]
        if a in ("--project-directory", "-f", "--env-file", "--profile"):
            if i + 1 >= len(args):
                sys.exit(1)
            val = args[i + 1]
            if a == "-f":
                compose_file = val
            elif a == "--env-file":
                env_files.append(val)
            elif a == "--profile":
                profiles.append(val)
            i += 2
        elif a.startswith("-"):
            sys.stderr.write(f"Mock compose: unknown option {a}\n")
            sys.exit(1)
        else:
            break

    if not compose_file or i >= len(args):
        sys.exit(1)

    subcmd = args[i]
    rest = args[i + 1:]
    env_map = resolve_compose_env(env_files)
    project, svcs = compose_services(compose_file, profiles, env_map)
    is_data = os.path.basename(compose_file) == "compose.data.yml"

    if subcmd == "config":
        if rest == ["--services"]:
            for s in svcs:
                print(s)
            return 0
        elif rest == ["--images"]:
            seen = []
            for s in svcs.values():
                if s["image"] not in seen:
                    seen.append(s["image"])
                    print(s["image"])
            return 0
        elif rest == ["--format", "json"]:
            out = {"services": {k: {"image": v["image"]} for k, v in svcs.items()}}
            print(json.dumps(out))
            return 0
        sys.stderr.write(f"Mock compose config: unsupported args {rest}\n")
        return 1

    if subcmd == "pull":
        def m(state):
            for s in svcs.values():
                img = s["image"]
                if img not in state["registry_images"]:
                    return 1
                state["local_images"][img] = state["registry_images"][img]
                state["counters"]["pulls"] += 1
            return 0
        return with_state(m)

    if subcmd == "ps":
        include_all = False
        quiet = False
        target = None
        for r in rest:
            if r == "-a":
                include_all = True
            elif r == "-q":
                quiet = True
            elif not r.startswith("-"):
                target = r
            else:
                return 1
        if not quiet:
            return 0
        state = read_state()
        for cid, c in state["containers"].items():
            if c["project"] != project:
                continue
            if target and c["service"] != target:
                continue
            if not include_all and c["status"] != "running":
                continue
            print(cid)
        return 0

    if subcmd == "up":
        pull_never = False
        j = 0
        while j < len(rest):
            r = rest[j]
            if r in ("-d", "--remove-orphans", "--wait"):
                j += 1
            elif r in ("--pull", "--wait-timeout"):
                if r == "--pull" and j + 1 < len(rest) and rest[j + 1] == "never":
                    pull_never = True
                j += 2
            else:
                sys.stderr.write(f"Mock compose up: unsupported flag {r}\n")
                return 1

        sleep_secs = float(read_state().get("faults", {}).get("sleep_on_up", 0))
        if sleep_secs > 0:
            time.sleep(sleep_secs)

        commit = env_map.get("RELEASE_COMMIT", "")

        def m(state):
            faults = state["faults"]
            if is_data:
                deploy_name = env_map.get("DEPLOYMENT_NAME", "")
                if f"{deploy_name}_internal" not in state["networks"]:
                    return 1
                for s in svcs.values():
                    for vol in s["volumes"]:
                        if vol not in state["volumes"]:
                            return 1
                state["counters"]["data_mutations"] += 1
            else:
                if commit in faults.get("fail_up_commits", []):
                    return 1
                if faults.get("fail_auto_rollback", False) and state["counters"].get("app_ups_failed_seen", 0) > 0:
                    return 1
                state["counters"]["app_ups"] += 1

            for sname, s in svcs.items():
                img = s["image"]
                if not is_data and pull_never and img not in state["local_images"]:
                    sys.stderr.write(f"Image missing locally with --pull never: {img}\n")
                    return 1
                if img in state["local_images"]:
                    img_id = state["local_images"][img]["id"]
                elif img in state["registry_images"]:
                    img_id = state["registry_images"][img]["id"]
                    state["local_images"][img] = state["registry_images"][img]
                else:
                    return 1

                existing_cid = None
                for cid, c in state["containers"].items():
                    if c["project"] == project and c["service"] == sname:
                        existing_cid = cid
                        break
                if existing_cid is None:
                    seq = state["counters"]["next_cid"]
                    state["counters"]["next_cid"] += 1
                    existing_cid = f"cid-{seq}"

                state["containers"][existing_cid] = {
                    "id": existing_cid,
                    "name": f"{project}-{sname}-1",
                    "project": project,
                    "service": sname,
                    "image": img,
                    "image_id": img_id,
                    "status": "running",
                    "health": "healthy" if s["health_enabled"] else "none",
                    "exit_code": 0,
                    "volumes": s["volumes"],
                    "queue_default": s["queue_default"],
                    "commit": commit,
                }

            dispatch = faults.get("dispatch_jobs_on_up", {}).get(commit, 0)
            if dispatch:
                state["queue_jobs"] += dispatch
            return 0

        rc = with_state(m)
        if rc != 0:
            def mark_fail(state):
                state["counters"]["app_ups_failed_seen"] = state["counters"].get("app_ups_failed_seen", 0) + 1
            with_state(mark_fail)
        return rc

    if subcmd == "stop":
        target = None
        for r in rest:
            if not r.startswith("-"):
                target = r
        if not target:
            return 1
        def m(state):
            state["stop_order"].append(target)
            for c in state["containers"].values():
                if c["project"] == project and c["service"] == target:
                    if state["faults"].get("force_kill_service") == target:
                        c["status"] = "exited"
                        c["exit_code"] = 137
                    else:
                        c["status"] = "exited"
                        c["exit_code"] = 0
            return 0
        return with_state(m)

    if subcmd == "rm":
        target = None
        for r in rest:
            if not r.startswith("-"):
                target = r
        if not target:
            return 1
        def m(state):
            to_del = [cid for cid, c in state["containers"].items() if c["project"] == project and c["service"] == target]
            for cid in to_del:
                del state["containers"][cid]
            return 0
        return with_state(m)

    if subcmd == "run":
        pull_never = "--pull" in rest and "never" in rest
        commit = env_map.get("RELEASE_COMMIT", "")
        cmd_str = " ".join(rest)

        def check_img(state):
            img = env_map.get("PHP_IMAGE", "")
            if pull_never and img not in state["local_images"]:
                return False
            return True
        if not read_state() or not check_img(read_state()):
            sys.stderr.write("PHP image missing locally for compose run\n")
            return 1

        if "artisan migrate --force" in cmd_str:
            def m(state):
                if commit in state["faults"].get("fail_migration_commits", []):
                    return 1
                state["counters"]["migrations_run"] += 1
                return 0
            return with_state(m)
        elif "Queue::connection" in cmd_str:
            state = read_state()
            if state["faults"].get("fail_queue_inspect", False):
                sys.stderr.write("Redis connection refused\n")
                return 1
            print(state["queue_jobs"])
            return 0
        sys.stderr.write(f"Mock compose run: unexpected cmd {cmd_str}\n")
        return 1

    if subcmd == "exec":
        expected_queue = None
        j = 0
        svc = None
        while j < len(rest):
            r = rest[j]
            if r == "-T":
                j += 1
            elif r in ("-e", "--user"):
                if r == "-e" and j + 1 < len(rest) and rest[j + 1].startswith("EXPECTED_QUEUE="):
                    expected_queue = rest[j + 1].split("=", 1)[1]
                j += 2
            elif r.startswith("-"):
                return 1
            else:
                svc = r
                break
        if not svc:
            return 1
        cmd_str = " ".join(rest[j + 1:])
        state = read_state()

        if state["faults"].get("fail_auto_rollback", False) and state["counters"].get("app_ups_failed_seen", 0) > 0:
            return 1

        target_c = None
        for c in state["containers"].values():
            if c["project"] == project and c["service"] == svc and c["status"] == "running":
                target_c = c
                break
        if not target_c:
            return 1

        if target_c.get("commit") in state["faults"].get("fail_post_up_commits", []):
            def mark_fail(st):
                st["counters"]["app_ups_failed_seen"] = st["counters"].get("app_ups_failed_seen", 0) + 1
            with_state(mark_fail)
            return 1

        if "artisan about" in cmd_str or "artisan horizon:status" in cmd_str:
            return 0
        if "config(\"queue.default\")" in cmd_str:
            actual = target_c.get("queue_default", "")
            if expected_queue is not None and actual != expected_queue:
                sys.stderr.write(f"Unexpected php queue.default: {actual} (expected {expected_queue})\n")
                return 1
            if expected_queue is None and actual != "redis":
                sys.stderr.write(f"Unexpected background queue.default: {actual} (expected redis)\n")
                return 1
            return 0

        sys.stderr.write(f"Mock compose exec: unexpected cmd {cmd_str}\n")
        return 1

    sys.stderr.write(f"Mock docker compose: unknown subcommand {subcmd}\n")
    return 1

def main():
    argv = sys.argv[1:]
    log_cmd(argv)
    if not argv:
        return 1

    if argv == ["info"]:
        return 0
    if argv[0] == "compose":
        return handle_compose(argv[1:])

    if argv[0] == "network":
        if argv[1] == "inspect" and len(argv) == 3:
            return 0 if argv[2] in read_state()["networks"] else 1
        if argv[1] == "create":
            net = argv[-1]
            def m(state):
                if net not in state["networks"]:
                    state["networks"].append(net)
                return 0
            return with_state(m)
        return 1

    if argv[0] == "volume":
        if argv[1] == "inspect" and len(argv) == 3:
            return 0 if argv[2] in read_state()["volumes"] else 1
        if argv[1] == "create" and len(argv) == 3:
            vol = argv[2]
            def m(state):
                if vol not in state["volumes"]:
                    state["volumes"].append(vol)
                return 0
            return with_state(m)
        return 1

    if argv[0] == "ps":
        vol_filter = None
        i = 1
        while i < len(argv):
            if argv[i] == "--filter" and i + 1 < len(argv):
                flt = argv[i + 1]
                if flt.startswith("volume="):
                    vol_filter = flt.split("=", 1)[1]
                i += 2
            elif argv[i] == "--format":
                i += 2
            elif argv[i] == "-a":
                i += 1
            else:
                return 1
        state = read_state()
        for c in state["containers"].values():
            if vol_filter and vol_filter not in c.get("volumes", []):
                continue
            print(f"{c['name']}|{c['project']}")
        return 0

    if argv[0] == "image" and len(argv) >= 2 and argv[1] == "inspect":
        fmt = "{{.Id}}"
        ref = None
        i = 2
        while i < len(argv):
            if argv[i] == "--format" and i + 1 < len(argv):
                fmt = argv[i + 1]
                i += 2
            elif argv[i].startswith("--format="):
                fmt = argv[i].split("=", 1)[1]
                i += 1
            elif argv[i].startswith("-"):
                return 1
            else:
                ref = argv[i]
                i += 1
        if not ref:
            return 1
        state = read_state()
        img = state["local_images"].get(ref)
        if not img:
            return 1
        if fmt == "{{.Id}}":
            print(img["id"])
            return 0
        if "org.opencontainers.image.revision" in fmt:
            print(img["revision"])
            return 0
        return 1

    if argv[0] == "pull" and len(argv) == 2:
        ref = argv[1]
        def m(state):
            if ref not in state["registry_images"]:
                return 1
            state["local_images"][ref] = state["registry_images"][ref]
            state["counters"]["pulls"] += 1
            return 0
        return with_state(m)

    if argv[0] == "inspect":
        fmt = ""
        cid = None
        i = 1
        while i < len(argv):
            if argv[i] == "--format" and i + 1 < len(argv):
                fmt = argv[i + 1]
                i += 2
            elif argv[i].startswith("--format="):
                fmt = argv[i].split("=", 1)[1]
                i += 1
            elif argv[i].startswith("-"):
                return 1
            else:
                cid = argv[i]
                i += 1
        if not cid:
            return 1
        c = read_state()["containers"].get(cid)
        if not c:
            return 1
        if fmt == "{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}":
            print(f"{c['status']}|{c['health']}")
            return 0
        if fmt == "{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}|{{.Image}}|{{.Config.Image}}":
            print(f"{c['status']}|{c['health']}|{c['image_id']}|{c['image']}")
            return 0
        if fmt == "{{.State.Status}}|{{.State.ExitCode}}":
            print(f"{c['status']}|{c['exit_code']}")
            return 0
        return 1

    sys.stderr.write(f"Mock docker: unknown command {' '.join(argv)}\n")
    return 1

if __name__ == "__main__":
    sys.exit(main())
EOF

    chmod +x "$bin_dir/sudo" "$bin_dir/curl" "$bin_dir/docker"
    export PATH="$bin_dir:$PATH"
}

setup_workspace() {
    local work="$TEST_ROOT/work"
    local deploy="$work/env"
    rm -rf -- "$work"

    "$REPO_ROOT/server/init-env.sh" \
        --dir "$deploy" \
        --name app-staging \
        --port 18081 \
        --preset laravel-horizon >/dev/null

    cat > "$deploy/shared/.env" <<'EOF'
APP_KEY=base64:testkey
DB_DATABASE=app_db
DB_USERNAME=app_user
DB_PASSWORD=secret
EOF

    cat > "$deploy/releases/d.env" <<EOF
RELEASE_COMMIT=$COMMIT_D
PHP_IMAGE=$IMG_PHP_D
WEBSERVER_IMAGE=$IMG_WEB_D
EOF

    cat > "$deploy/releases/e.env" <<EOF
RELEASE_COMMIT=$COMMIT_E
PHP_IMAGE=$IMG_PHP_E
WEBSERVER_IMAGE=$IMG_WEB_E
COMPOSE_PROFILES=background
RELEASE_QUEUE_CONNECTION=redis
RELEASE_BACKGROUND_ENABLED=true
EOF

    cat > "$deploy/releases/e2.env" <<EOF
RELEASE_COMMIT=$COMMIT_E2
PHP_IMAGE=$IMG_PHP_E2
WEBSERVER_IMAGE=$IMG_WEB_E2
COMPOSE_PROFILES=background
RELEASE_QUEUE_CONNECTION=redis
RELEASE_BACKGROUND_ENABLED=true
EOF

    cat > "$deploy/releases/f.env" <<EOF
RELEASE_COMMIT=$COMMIT_F
PHP_IMAGE=$IMG_PHP_F
WEBSERVER_IMAGE=$IMG_WEB_F
COMPOSE_PROFILES=background
RELEASE_QUEUE_CONNECTION=redis
RELEASE_BACKGROUND_ENABLED=true
EOF

    python3 - <<PY
import json
state = {
    "networks": [],
    "volumes": [],
    "registry_images": {
        "$IMG_PHP_D": {"id": "sha256:phpd", "revision": "$COMMIT_D"},
        "$IMG_WEB_D": {"id": "sha256:webd", "revision": "$COMMIT_D"},
        "$IMG_PHP_E": {"id": "sha256:phpe", "revision": "$COMMIT_E"},
        "$IMG_WEB_E": {"id": "sha256:webe", "revision": "$COMMIT_E"},
        "$IMG_PHP_E2": {"id": "sha256:phpe2", "revision": "$COMMIT_E2"},
        "$IMG_WEB_E2": {"id": "sha256:webe2", "revision": "$COMMIT_E2"},
        "$IMG_PHP_F": {"id": "sha256:phpf", "revision": "$COMMIT_F"},
        "$IMG_WEB_F": {"id": "sha256:webf", "revision": "$COMMIT_F"},
        "postgres:16-alpine": {"id": "sha256:pg16", "revision": ""},
        "redis:7-alpine": {"id": "sha256:redis7", "revision": ""},
    },
    "local_images": {},
    "containers": {},
    "queue_jobs": 0,
    "http_status": 200,
    "stop_order": [],
    "counters": {
        "next_cid": 1,
        "pulls": 0,
        "migrations_run": 0,
        "data_mutations": 0,
        "app_ups": 0,
        "app_ups_failed_seen": 0,
    },
    "faults": {
        "fail_migration_commits": [],
        "fail_up_commits": [],
        "fail_post_up_commits": [],
        "fail_auto_rollback": False,
        "force_kill_service": "",
        "fail_queue_inspect": False,
        "sleep_on_up": 0,
        "dispatch_jobs_on_up": {},
    },
}
with open("$TEST_ROOT/state/state.json", "w") as f:
    json.dump(state, f, indent=2)
with open("$TEST_ROOT/state/commands.log", "w") as f:
    pass
PY
}

mutate_state() {
    python3 -c "
import json, sys
with open('$TEST_ROOT/state/state.json') as f:
    s = json.load(f)
$1
with open('$TEST_ROOT/state/state.json', 'w') as f:
    json.dump(s, f, indent=2)
"
}

reset_counters() {
    mutate_state '
s["stop_order"] = []
s["counters"]["pulls"] = 0
s["counters"]["migrations_run"] = 0
s["counters"]["data_mutations"] = 0
s["counters"]["app_ups"] = 0
s["counters"]["app_ups_failed_seen"] = 0
'
}

assert_state() {
    if ! python3 -c "
import json, sys
with open('$TEST_ROOT/state/state.json') as f:
    s = json.load(f)
assert $1, f'State assertion failed: $2 | state={json.dumps(s)}'
"; then
        fail_test "state check" "$2"
        return 1
    fi
}

pass_test() {
    printf 'PASS: %s\n' "$1"
    ((PASSED += 1))
}

fail_test() {
    printf 'FAIL: %s — %s\n' "$1" "$2" >&2
    ((FAILED += 1))
}

run_expect_zero() {
    local label="$1"; shift
    if "$@" >"$TEST_ROOT/last.out" 2>&1; then
        return 0
    else
        fail_test "$label" "expected exit 0, got nonzero: $(tail -n 10 "$TEST_ROOT/last.out")"
        return 1
    fi
}

run_expect_nonzero() {
    local label="$1"; shift
    if "$@" >"$TEST_ROOT/last.out" 2>&1; then
        fail_test "$label" "expected nonzero exit, got 0"
        return 1
    else
        return 0
    fi
}

provision_and_deploy_d() {
    local d="$TEST_ROOT/work/env"
    "$d/provision.sh" --create >/dev/null
    "$d/deploy.sh" "$d/releases/d.env" >/dev/null
    reset_counters
}

provision_and_deploy_e() {
    local d="$TEST_ROOT/work/env"
    provision_and_deploy_d
    "$d/deploy.sh" "$d/releases/e.env" >/dev/null
    reset_counters
}

install_mocks

export HEALTH_ATTEMPTS=2
export HEALTH_INTERVAL=0
export STARTUP_TIMEOUT=10

# 1. Historical manifest resolves to sync
setup_workspace
d="$TEST_ROOT/work/env"
"$d/provision.sh" --create >/dev/null
if run_expect_zero "1" "$d/deploy.sh" "$d/releases/d.env" \
    && assert_state 'set(c["service"] for c in s["containers"].values() if c["project"] == "app-staging") == {"php", "webserver"}' "services" \
    && assert_state '[c["queue_default"] for c in s["containers"].values() if c["project"] == "app-staging" and c["service"] == "php"] == ["sync"]' "php sync"
then pass_test "1. Historical manifest resolves to sync"; fi

# 2. New manifest resolves to Redis and background profile
setup_workspace
d="$TEST_ROOT/work/env"
"$d/provision.sh" --create >/dev/null
if run_expect_zero "2" "$d/deploy.sh" "$d/releases/e.env" \
    && assert_state 'set(c["service"] for c in s["containers"].values() if c["project"] == "app-staging") == {"php", "webserver", "horizon", "scheduler"}' "services" \
    && assert_state 'all(c["queue_default"] == "redis" for c in s["containers"].values() if c["project"] == "app-staging" and c["service"] in ("php", "horizon", "scheduler"))' "redis queue"
then pass_test "2. New manifest resolves to Redis and background profile"; fi

# 3. Conflicting capabilities rejected
setup_workspace
d="$TEST_ROOT/work/env"
"$d/provision.sh" --create >/dev/null
cat > "$d/releases/conflict1.env" <<EOF
RELEASE_COMMIT=$COMMIT_E
PHP_IMAGE=$IMG_PHP_E
WEBSERVER_IMAGE=$IMG_WEB_E
COMPOSE_PROFILES=background
RELEASE_BACKGROUND_ENABLED=false
EOF
cat > "$d/releases/conflict2.env" <<EOF
RELEASE_COMMIT=$COMMIT_E
PHP_IMAGE=$IMG_PHP_E
WEBSERVER_IMAGE=$IMG_WEB_E
RELEASE_QUEUE_CONNECTION=redis
EOF
if run_expect_nonzero "3a" "$d/deploy.sh" "$d/releases/conflict1.env" \
    && run_expect_nonzero "3b" "$d/deploy.sh" "$d/releases/conflict2.env" \
    && assert_state 's["counters"]["app_ups"] == 0 and s["counters"]["migrations_run"] == 0' "no mutation"
then pass_test "3. Conflicting capabilities rejected"; fi

# 4. Infrastructure overrides and duplicate keys rejected
setup_workspace
d="$TEST_ROOT/work/env"
"$d/provision.sh" --create >/dev/null
cat > "$d/releases/override.env" <<EOF
RELEASE_COMMIT=$COMMIT_D
PHP_IMAGE=$IMG_PHP_D
WEBSERVER_IMAGE=$IMG_WEB_D
DEPLOYMENT_NAME=hijacked
EOF
cat > "$d/releases/badimg.env" <<EOF
RELEASE_COMMIT=$COMMIT_D
PHP_IMAGE=$IMG_PHP_D
WEBSERVER_IMAGE=$IMG_WEB_D
POSTGRES_IMAGE=ghcr.io/example/pg@sha256:9999999999999999999999999999999999999999999999999999999999999999
EOF
cat > "$d/releases/dup.env" <<EOF
RELEASE_COMMIT=$COMMIT_D
PHP_IMAGE=$IMG_PHP_D
PHP_IMAGE=$IMG_PHP_E
WEBSERVER_IMAGE=$IMG_WEB_D
EOF
if run_expect_nonzero "4a" "$d/deploy.sh" "$d/releases/override.env" \
    && run_expect_nonzero "4b" "$d/deploy.sh" "$d/releases/badimg.env" \
    && run_expect_nonzero "4c" "$d/deploy.sh" "$d/releases/dup.env" \
    && assert_state 's["counters"]["app_ups"] == 0' "no mutation"
then pass_test "4. Infrastructure overrides and duplicate keys rejected"; fi

# 5. Fresh provisioning creates required resources
setup_workspace
d="$TEST_ROOT/work/env"
if run_expect_zero "5" "$d/provision.sh" --create \
    && assert_state '"app-staging_internal" in s["networks"]' "network" \
    && assert_state 'set(s["volumes"]) == {"app-staging_postgres_data", "app-staging_redis_data"}' "volumes" \
    && assert_state 'set(c["service"] for c in s["containers"].values() if c["project"] == "app-staging-data") == {"postgres", "redis"}' "data svcs"
then pass_test "5. Fresh provisioning creates required resources"; fi

# 6. Existing provisioning rejects missing resources and never creates them
setup_workspace
d="$TEST_ROOT/work/env"
mutate_state 's["networks"] = ["app-staging_internal"]; s["volumes"] = ["app-staging_postgres_data"]'
if run_expect_nonzero "6" "$d/provision.sh" --existing \
    && assert_state '"app-staging_redis_data" not in s["volumes"]' "missing volume not created"
then pass_test "6. Existing provisioning rejects missing resources"; fi

# 7. Foreign-project containers using persistent volumes rejected
setup_workspace
d="$TEST_ROOT/work/env"
mutate_state '
s["networks"] = ["app-staging_internal"]
s["volumes"] = ["app-staging_postgres_data", "app-staging_redis_data"]
s["containers"]["legacy-pg"] = {
    "id": "legacy-pg", "name": "app-staging-postgres-1", "project": "app-staging",
    "service": "postgres", "image": "postgres:16-alpine", "image_id": "sha256:pg16",
    "status": "exited", "health": "none", "exit_code": 0,
    "volumes": ["app-staging_postgres_data"], "queue_default": "", "commit": ""
}
'
if run_expect_nonzero "7" "$d/provision.sh" --existing \
    && assert_state 's["counters"]["data_mutations"] == 0' "no data mutation"
then pass_test "7. Foreign-project containers using persistent volumes rejected"; fi

# 8. Successful deployment records correct manifests and preserves data stack
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_d
pg_before="$(python3 -c "import json; s=json.load(open('$TEST_ROOT/state/state.json')); print([c['id'] for c in s['containers'].values() if c['service']=='postgres'][0])")"
if run_expect_zero "8" "$d/deploy.sh" "$d/releases/e.env" \
    && cmp -s "$d/release.env" "$d/releases/e.env" \
    && cmp -s "$d/previous-release.env" "$d/releases/d.env" \
    && [[ ! -e "$d/failed-release.env" ]] \
    && assert_state 's["counters"]["migrations_run"] == 1 and s["counters"]["data_mutations"] == 0' "counts" \
    && assert_state "[c['id'] for c in s['containers'].values() if c['service']=='postgres'][0] == '$pg_before'" "pg id preserved"
then pass_test "8. Successful deployment records correct manifests"; fi

# 9. Identical healthy release is a no-op
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_e
if run_expect_zero "9" "$d/deploy.sh" "$d/releases/e.env" \
    && cmp -s "$d/release.env" "$d/releases/e.env" \
    && cmp -s "$d/previous-release.env" "$d/releases/d.env" \
    && assert_state 's["counters"]["migrations_run"] == 0 and s["counters"]["app_ups"] == 0' "noop"
then pass_test "9. Identical healthy release is a no-op"; fi

# 10. Failed activation restores and verifies original release
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_e
mutate_state "s['faults']['fail_post_up_commits'] = ['$COMMIT_F']"
if run_expect_nonzero "10" "$d/deploy.sh" "$d/releases/f.env" \
    && cmp -s "$d/release.env" "$d/releases/e.env" \
    && cmp -s "$d/previous-release.env" "$d/releases/d.env" \
    && cmp -s "$d/failed-release.env" "$d/releases/f.env" \
    && assert_state "all(c['image'] in ('$IMG_PHP_E', '$IMG_WEB_E') for c in s['containers'].values() if c['project']=='app-staging')" "restored E" \
    && grep -q "Previous release restored and verified." "$TEST_ROOT/last.out"
then pass_test "10. Failed activation restores and verifies original release"; fi

# 11. Failed automatic rollback reports intervention required
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_e
mutate_state "s['faults']['fail_up_commits'] = ['$COMMIT_F']; s['faults']['fail_auto_rollback'] = True"
if run_expect_nonzero "11" "$d/deploy.sh" "$d/releases/f.env" \
    && cmp -s "$d/failed-release.env" "$d/releases/f.env" \
    && grep -q "Automatic rollback also failed. Manual intervention required." "$TEST_ROOT/last.out"
then pass_test "11. Failed automatic rollback reports intervention required"; fi

# 12. Migration failure blocks activation and retains marker
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_e
mutate_state "s['faults']['fail_migration_commits'] = ['$COMMIT_F']"
if run_expect_nonzero "12" "$d/deploy.sh" "$d/releases/f.env" \
    && cmp -s "$d/failed-release.env" "$d/releases/f.env" \
    && assert_state "s['counters']['app_ups'] == 0" "no activation" \
    && assert_state "all(c['image'] in ('$IMG_PHP_E', '$IMG_WEB_E') for c in s['containers'].values() if c['project']=='app-staging')" "still E"
then pass_test "12. Migration failure blocks activation and retains marker"; fi

# 13. Offline rollback does not pull available images
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_e
if run_expect_zero "13" "$d/rollback.sh" \
    && cmp -s "$d/release.env" "$d/releases/d.env" \
    && cmp -s "$d/previous-release.env" "$d/releases/e.env" \
    && assert_state 's["counters"]["pulls"] == 0 and s["counters"]["migrations_run"] == 0' "offline no pull or migrate"
then pass_test "13. Offline rollback does not pull available images"; fi

# 14. Manual rollback rejects mismatched runtime images
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_e
mutate_state "
for c in s['containers'].values():
    if c['project'] == 'app-staging' and c['service'] == 'php':
        c['image'] = '$IMG_PHP_F'
        c['image_id'] = 'sha256:phpf'
"
if run_expect_nonzero "14" "$d/rollback.sh" \
    && cmp -s "$d/release.env" "$d/releases/e.env" \
    && assert_state 's["counters"]["app_ups"] == 0' "no rollback up"
then pass_test "14. Manual rollback rejects mismatched runtime images"; fi

# 15. Background-to-background deployment permits compatible queued jobs
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_e
mutate_state 's["queue_jobs"] = 5'
if run_expect_zero "15" "$d/deploy.sh" "$d/releases/e2.env" \
    && cmp -s "$d/release.env" "$d/releases/e2.env" \
    && assert_state 's["queue_jobs"] == 5 and s["counters"]["migrations_run"] == 1' "jobs preserved"
then pass_test "15. Background-to-background deployment permits compatible queued jobs"; fi

# 16. Background-disabling rollback rejects outstanding jobs
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_e
mutate_state 's["queue_jobs"] = 3'
if run_expect_nonzero "16" "$d/rollback.sh" \
    && cmp -s "$d/release.env" "$d/releases/e.env" \
    && cmp -s "$d/previous-release.env" "$d/releases/d.env" \
    && [[ -f "$d/failed-release.env" ]] \
    && assert_state 's["stop_order"] == ["scheduler", "webserver", "php", "horizon"]' "stop order" \
    && assert_state 's["queue_jobs"] == 3 and s["counters"]["migrations_run"] == 0' "jobs preserved" \
    && assert_state 'all(c["status"] == "running" for c in s["containers"].values() if c["project"] == "app-staging")' "original restored"
then pass_test "16. Background-disabling rollback rejects outstanding jobs"; fi

# 17. Automatic rollback cannot bypass queue protection
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_d
mutate_state "s['faults']['dispatch_jobs_on_up']['$COMMIT_E'] = 2; s['faults']['fail_post_up_commits'] = ['$COMMIT_E']"
if run_expect_nonzero "17" "$d/deploy.sh" "$d/releases/e.env" \
    && cmp -s "$d/release.env" "$d/releases/d.env" \
    && [[ -f "$d/failed-release.env" ]] \
    && assert_state 's["queue_jobs"] == 2 and s["stop_order"] == ["scheduler", "webserver", "php", "horizon"]' "auto-rollback queue guard" \
    && grep -q "Automatic rollback also failed. Manual intervention required." "$TEST_ROOT/last.out"
then pass_test "17. Automatic rollback cannot bypass queue protection"; fi

# 18. Graceful shutdown failure rejects transition (exit 137)
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_e
mutate_state 's["faults"]["force_kill_service"] = "horizon"'
if run_expect_nonzero "18" "$d/rollback.sh" \
    && cmp -s "$d/release.env" "$d/releases/e.env" \
    && assert_state 'all(c["status"] == "running" for c in s["containers"].values() if c["project"] == "app-staging")' "restored" \
    && grep -q "graceful shutdown failed or timed out" "$TEST_ROOT/last.out"
then pass_test "18. Graceful shutdown failure rejects transition"; fi

# 19. Redis inspection failure distinguished from outstanding jobs
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_e
mutate_state 's["faults"]["fail_queue_inspect"] = True'
if run_expect_nonzero "19" "$d/rollback.sh" \
    && grep -q "Redis queue inspection failed" "$TEST_ROOT/last.out" \
    && ! grep -q "Redis queues contain outstanding jobs" "$TEST_ROOT/last.out"
then pass_test "19. Redis inspection failure distinguished from outstanding jobs"; fi

# 20. Unresolved marker blocks deployment and rollback
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_e
cp "$d/releases/f.env" "$d/failed-release.env"
if run_expect_nonzero "20a" "$d/deploy.sh" "$d/releases/e2.env" \
    && run_expect_nonzero "20b" "$d/rollback.sh" \
    && assert_state 's["counters"]["pulls"] == 0 and s["counters"]["app_ups"] == 0' "blocked early"
then pass_test "20. Unresolved marker blocks deployment and rollback"; fi

# 21. Status exits nonzero when marker remains even if HTTP 200 and containers healthy
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_e
cp "$d/releases/f.env" "$d/failed-release.env"
if run_expect_nonzero "21" "$d/status.sh" \
    && grep -q "HTTP health check passed" "$TEST_ROOT/last.out"
then pass_test "21. Status exits nonzero when marker remains"; fi

# 22. Missing or unhealthy required service detected
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_e
mutate_state "
for c in s['containers'].values():
    if c['project'] == 'app-staging' and c['service'] == 'horizon':
        c['status'] = 'exited'
"
if run_expect_nonzero "22" "$d/status.sh" \
    && grep -q "HTTP health check passed" "$TEST_ROOT/last.out"
then pass_test "22. Missing or unhealthy required service detected"; fi

# 23. Disabled background containers removed
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_e
if run_expect_zero "23" "$d/rollback.sh" \
    && assert_state 'set(c["service"] for c in s["containers"].values() if c["project"] == "app-staging") == {"php", "webserver"}' "bg removed"
then pass_test "23. Disabled background containers removed"; fi

# 24. Concurrent deployment rejected
setup_workspace
d="$TEST_ROOT/work/env"
provision_and_deploy_e
mutate_state 's["faults"]["sleep_on_up"] = 2'
"$d/deploy.sh" "$d/releases/e2.env" >"$TEST_ROOT/bg.out" 2>&1 &
bg_pid=$!
sleep 0.5
if run_expect_nonzero "24" "$d/deploy.sh" "$d/releases/f.env" \
    && grep -q "Another deployment operation is in progress." "$TEST_ROOT/last.out" \
    && wait "$bg_pid" \
    && cmp -s "$d/release.env" "$d/releases/e2.env"
then pass_test "24. Concurrent deployment rejected"; fi

# 25. Root CI deploy wrapper reads stdin manifest, saves immutable release, and deploys
setup_workspace
d="$TEST_ROOT/work/env"
"$d/provision.sh" --create >/dev/null
if "$REPO_ROOT/server/docker-versioning-ci-deploy" "$d" < "$d/releases/e.env" >"$TEST_ROOT/last.out" 2>&1 \
    && [[ -f "$d/releases/${COMMIT_E:0:7}.env" ]] \
    && cmp -s "$d/release.env" "$d/releases/e.env"
then pass_test "25. CI deploy wrapper deploys piped release manifest"; fi

# 26. Root CI deploy wrapper rejects path traversal and invalid manifests
setup_workspace
d="$TEST_ROOT/work/env"
if ! "$REPO_ROOT/server/docker-versioning-ci-deploy" "$d/../env" < "$d/releases/e.env" >/dev/null 2>&1 \
    && ! "$REPO_ROOT/server/docker-versioning-ci-deploy" "$d" <<< "INVALID=1" >/dev/null 2>&1
then pass_test "26. CI deploy wrapper rejects path traversal and invalid manifests"; fi

EXPECTED_TESTS=26

printf '\n=== SUMMARY ===\n'
printf 'Passed: %d  Failed: %d  Expected: %d\n' \
    "$PASSED" "$FAILED" "$EXPECTED_TESTS"

if (( FAILED != 0 || PASSED != EXPECTED_TESTS )); then
    printf 'ERROR: Behavioral test suite did not pass all scenarios.\n' >&2
    exit 1
fi

printf 'PASS: All %d behavioral test scenarios passed.\n' "$EXPECTED_TESTS"
