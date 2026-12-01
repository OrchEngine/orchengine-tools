#!/usr/bin/env bash
# The build and test phases of `orche verify`, run concurrently.
#
# `orche check` has already passed. gen-proto writes src/proto_gen and the build
# writes the Vite bundle, so both finish first; the independent test, generation,
# and end-to-end phases then overlap. Each phase keeps its output in
# `.tmp/verify/` and only a failure is printed, so a concurrent gate still reads
# as one report.
set -uo pipefail

target="${1:-$(pwd)}"
tsan="${2:-1}"
cd "$target" || exit 1

tasks="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
logs="$target/.tmp/verify"
rm -rf "$logs"
mkdir -p "$logs"

if ! zig build gen-proto; then
    echo "orche verify: gen-proto failed" >&2
    exit 1
fi
if ! zig build; then
    echo "orche verify: zig build failed" >&2
    exit 1
fi

pids=()
names=()

phase() {
    local name="$1"
    shift
    printf 'orche verify: %s\n' "$name"
    ( "$@" ) >"$logs/$name.log" 2>&1 &
    pids+=("$!")
    names+=("$name")
}

phase test zig build test
phase generation bash "$tasks/generation-check.sh" "$target"
phase e2e bash "$tasks/workflow-e2e.sh" "$target"
if [ "$tsan" = "1" ]; then
    phase tsan zig build test -Dtsan=true
fi

failed=0
for i in "${!pids[@]}"; do
    if wait "${pids[$i]}"; then
        printf 'orche verify: %s ok\n' "${names[$i]}"
    else
        printf 'orche verify: %s FAILED (log: %s/%s.log)\n' \
            "${names[$i]}" "$logs" "${names[$i]}" >&2
        sed 's/^/  /' "$logs/${names[$i]}.log" >&2
        failed=1
    fi
done
exit "$failed"
