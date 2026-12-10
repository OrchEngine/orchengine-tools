#!/usr/bin/env bash
set -euo pipefail

target="${1:-$(pwd)}"
cd "$target" || exit 1

bin="${ZIG_OUT:-$target/zig-out}/bin/orchengine-editor"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

"$bin" generate-all \
    --workflows customworkflows/definitions \
    --output "$tmp"

list_generated() {
    local dir="$1"
    (cd "$dir" && find . -maxdepth 1 -type f \
        \( -name '*_workflow_gen.zig' -o -name 'workflows.zig' -o -name 'registry.zon' \) \
        -exec basename {} \; | sort)
}
expected="$(list_generated "$tmp")"
actual="$(list_generated customworkflows)"
if [ "$expected" != "$actual" ]; then
    echo "generated file set differs from the current definition set" >&2
    printf 'expected:\n%s\nactual:\n%s\n' "$expected" "$actual" >&2
    exit 1
fi

for file in $expected; do
    if ! cmp -s "$tmp/$file" "customworkflows/$file"; then
        echo "customworkflows/$file is stale; run 'zig build && ./zig-out/bin/orchengine-editor generate-all'" >&2
        exit 1
    fi
done

"$bin" openapi --output "$tmp"
if ! cmp -s "$tmp/openapi.json" "src/editor/editor/graph/openapi.json"; then
    echo "src/editor/editor/graph/openapi.json is stale; run 'zig build && ./zig-out/bin/orchengine-editor openapi --output src/editor/editor/graph'" >&2
    exit 1
fi

if [ -n "$(git status --porcelain -- customworkflows/*_workflow_gen.zig customworkflows/workflows.zig customworkflows/registry.zon src/editor/editor/graph/openapi.json)" ]; then
    git status --short -- customworkflows/*_workflow_gen.zig customworkflows/workflows.zig customworkflows/registry.zon src/editor/editor/graph/openapi.json
    echo "generated files are stale; commit the regenerated output" >&2
    exit 1
fi
