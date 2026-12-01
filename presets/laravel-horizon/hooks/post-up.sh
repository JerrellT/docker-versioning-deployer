#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

# shellcheck source=/dev/null
source "${RUNNER_LIB:-$SCRIPT_DIR/../lib/common.sh}"

CANDIDATE="${1:?Release manifest path is required}"

expected_queue="sync"
if has_profile "$CANDIDATE" "background"; then
    expected_queue="redis"
fi

info "Verifying Laravel runtime, PostgreSQL, Redis, and queue.default=$expected_queue..."

# shellcheck disable=SC2016
app_compose "$CANDIDATE" exec -T -e "EXPECTED_QUEUE=$expected_queue" --user 1000:1000 php php -r '
    require "vendor/autoload.php";
    $app = require "bootstrap/app.php";
    $app->make(\Illuminate\Contracts\Console\Kernel::class)->bootstrap();

    \Illuminate\Support\Facades\DB::connection()->getPdo();
    \Illuminate\Support\Facades\Redis::connection()->ping();

    $expected = getenv("EXPECTED_QUEUE");
    $actual = (string) config("queue.default");
    if ($actual !== $expected) {
        fwrite(STDERR, "Unexpected php queue.default: {$actual} (expected {$expected})\n");
        exit(1);
    }
'

app_compose "$CANDIDATE" exec -T --user 1000:1000 php php artisan about --only=environment >/dev/null

if [[ "$expected_queue" == "redis" ]]; then
    info "Verifying Horizon and scheduler queue configuration..."

    # shellcheck disable=SC2016
    for bg_svc in horizon scheduler; do
        app_compose "$CANDIDATE" exec -T --user 1000:1000 "$bg_svc" php -r '
            require "vendor/autoload.php";
            $app = require "bootstrap/app.php";
            $app->make(\Illuminate\Contracts\Console\Kernel::class)->bootstrap();

            $actual = (string) config("queue.default");
            if ($actual !== "redis") {
                fwrite(STDERR, "Unexpected background queue.default: {$actual} (expected redis)\n");
                exit(1);
            }
        '
    done

    app_compose "$CANDIDATE" exec -T --user 1000:1000 horizon php artisan horizon:status
fi

success "Laravel post-up verification passed."
