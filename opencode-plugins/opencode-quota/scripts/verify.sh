#!/bin/bash
# Verify a dependency update and the build from this repository's own source.
set -euo pipefail
if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [[ "$1" != /* || -e "$1" || -L "$1" ]]; }; then
  echo "Usage: $0 [absolute-path-for-new-dist-directory]" >&2
  exit 2
fi
output_dist=${1:-}
plugin_dir=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/quota-verify.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir -- "$work/plugin"
tar -C "$plugin_dir" --exclude=./node_modules --exclude=./dist -cf - . |
  tar -C "$work/plugin" -xf -
cd -- "$work/plugin"

registry=https://registry.npmjs.org/
node scripts/check-lock.mjs
npm ci --registry="$registry" --ignore-scripts --no-audit --no-fund
npm audit signatures --registry="$registry"
npm audit --registry="$registry" --audit-level=high

# Build tools execute dependency code. Give them no network, credentials,
# workspace access, or write access to the inputs used by the fixtures.
node_prefix=$(dirname "$(dirname "$(realpath "$(command -v node)")")")
mkdir "$work/build"
timeout 180 bwrap --unshare-all --die-with-parent --clearenv \
  --ro-bind /usr /usr --ro-bind /bin /bin --ro-bind /lib /lib --ro-bind /lib64 /lib64 \
  --dev /dev --proc /proc --tmpfs /tmp \
  --ro-bind "$node_prefix" /node \
  --bind "$work/build" /build \
  --ro-bind "$PWD/node_modules" /build/node_modules \
  --ro-bind "$PWD/src" /build/src \
  --ro-bind "$PWD/.github" /build/.github \
  --ro-bind "$PWD/package.json" /build/package.json \
  --ro-bind "$PWD/tsconfig.json" /build/tsconfig.json \
  --setenv HOME /tmp --setenv PATH /node/bin:/usr/bin:/bin --chdir /build \
  /node/bin/npm run build

if [ ! -d "$work/build/dist" ] || [ -L "$work/build/dist" ]; then
  echo "Build did not produce a dist directory" >&2
  exit 1
fi
unexpected=$(find "$work/build/dist" \( -name '.*' -o \( ! -type d ! -type f \) \) -print -quit)
if [ -n "$unexpected" ]; then
  echo "Build output must contain only regular files and directories without hidden entries" >&2
  exit 1
fi
mv -- "$work/build/dist" dist
if [ -z "$output_dist" ]; then
  diff -qr -- "$plugin_dir/dist" dist
fi
source scripts/quota-verify-features.sh
quota_verify_features "$PWD" "$work"
node "$plugin_dir/../opencode-quota-rune/tests/fixture-harness.js"
if [ -n "$output_dist" ]; then
  mv -T --no-clobber -- dist "$output_dist"
  test ! -e dist
fi
