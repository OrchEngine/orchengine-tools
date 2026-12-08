#!/usr/bin/env bash
# Mock tests for patch-worker-gateway.sh and zulip-upgrade-safe.sh.
#
# Everything runs against fixtures and stubs inside a mktemp sandbox:
# curl/systemctl/sudo are replaced via PATH, all deployment paths are
# redirected with the scripts' ZULIP_*_SAFE_*/ZULIP_GATEWAY_* overrides,
# and fakery tarballs are generated locally with real SHA256 digests.
# The helper's root check is satisfied with `unshare -Ur` (a user
# namespace), never real root. Nothing here touches production paths,
# the network, systemd, or credentials.
#
# Usage: bash zig/deploy/test-shell-scripts.sh
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATEWAY="$SCRIPT_DIR/patch-worker-gateway.sh"
HELPER="$SCRIPT_DIR/zulip-upgrade-safe.sh"

pass_count=0
fail_count=0
ok() {
  pass_count=$((pass_count + 1))
  printf 'ok   %s\n' "$1"
}
bad() {
  fail_count=$((fail_count + 1))
  printf 'FAIL %s\n' "$1"
  if [ -n "${2:-}" ]; then
    printf '%s\n' "$2" | sed 's/^/     | /'
  fi
}
expect_zero() { # name status output
  if [ "$2" -eq 0 ]; then ok "$1"; else bad "$1" "exit=$2 output: $3"; fi
}
expect_nonzero() { # name status output
  if [ "$2" -ne 0 ]; then ok "$1"; else bad "$1" "exit=0 (wanted non-zero) output: $3"; fi
}
assert_contains() { # name haystack needle
  case "$2" in
    *"$3"*) ok "$1" ;;
    *) bad "$1" "missing [$3] in: $2" ;;
  esac
}
assert_not_contains() { # name haystack needle
  case "$2" in
    *"$3"*) bad "$1" "unexpected [$3] in: $2" ;;
    *) ok "$1" ;;
  esac
}
assert_eq() { # name expected actual
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi
}
assert_exists() { # name path
  if [ -e "$2" ]; then ok "$1"; else bad "$1" "missing file: $2"; fi
}
assert_not_exists() { # name path
  if [ ! -e "$2" ]; then ok "$1"; else bad "$1" "unexpected file: $2"; fi
}
assert_file_contains() { # name path needle
  if grep -Fq -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1" "[$3] not in $2"; fi
}
assert_no_staged_leftovers() { # name -- no .${tarball}.tmp.XXXXXX in $WORK
  local leftovers
  leftovers="$(find "$WORK" -maxdepth 1 -name '.*.tmp.*' -print 2>/dev/null)"
  assert_eq "$1" "" "$leftovers"
}

# --- Sandbox, fixtures, stubs -------------------------------------------------
SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/zulip-upgrade-test.XXXXXX")"
trap 'rm -rf "$SANDBOX"' EXIT
FIXTURES="$SANDBOX/fixtures"
FAKEBIN="$SANDBOX/fakebin"
WORK="$SANDBOX/work"
MARKERS="$SANDBOX/markers"
VERSION_FILE="$SANDBOX/version.py"
FLAG_FILE="$SANDBOX/update-available.txt"
LOCK_FILE="$SANDBOX/zulip-upgrade.lock"
UPDATE_CHECK="$SANDBOX/zulip-update-check.sh"
MOCK_UPGRADE="$SANDBOX/upgrade-zulip"
MOCK_HELPER="$SANDBOX/mock-helper.sh"
GATEWAY_LOG="$SANDBOX/zulip-upgrade-agent.log"
REBOOT_FILE="$SANDBOX/reboot-required.pkgs"
mkdir -p "$FIXTURES" "$FAKEBIN"

printf 'fake zulip server 13.4 tarball\n' > "$FIXTURES/zulip-server-13.4.tar.gz"
printf 'fake zulip server 13.3 tarball\n' > "$FIXTURES/zulip-server-13.3.tar.gz"
printf 'fake zulip server 13.9 tarball\n' > "$FIXTURES/zulip-server-13.9.tar.gz"
printf 'fake zulip server 13.10 tarball\n' > "$FIXTURES/zulip-server-13.10.tar.gz"
SHA34="$(sha256sum "$FIXTURES/zulip-server-13.4.tar.gz" | awk '{print $1}')"
SHA33="$(sha256sum "$FIXTURES/zulip-server-13.3.tar.gz" | awk '{print $1}')"
SHA39="$(sha256sum "$FIXTURES/zulip-server-13.9.tar.gz" | awk '{print $1}')"
SHA310="$(sha256sum "$FIXTURES/zulip-server-13.10.tar.gz" | awk '{print $1}')"
FORGED_SHA="$(printf '0%.0s' $(seq 1 64))"
UPPER_SHA="$(printf 'A%.0s' $(seq 1 64))"
# Components far beyond int64 range, for exact numeric comparison tests:
# HUGE_A -> HUGE_B is a true forward step in the last digit; HUGE_C
# (20-digit minor, 1e19) -> HUGE_D (19-digit minor) is a downgrade.
HUGE_A="13.$(printf '9%.0s' $(seq 1 18))8"
HUGE_B="13.$(printf '9%.0s' $(seq 1 18))9"
HUGE_C="13.1$(printf '0%.0s' $(seq 1 19))"
HUGE_D="13.$(printf '9%.0s' $(seq 1 19))"

cat > "$FAKEBIN/curl" <<'EOF'
#!/usr/bin/env bash
set -u
out=""
download=0
writefmt=0
url=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out="$arg"; prev=""; continue; fi
  case "$arg" in
    -o) prev="-o" ;;
    -O) download=1 ;;
    *http_code*) writefmt=1 ;;
    http://*|https://*) url="$arg" ;;
  esac
done
base="$(basename "$url")"
if [ "$writefmt" = 1 ]; then printf '200'; exit 0; fi
if [ "$base" = "SHA256SUMS.txt" ] && [ "${FAKE_MUTATE_VERSION:-0}" = 1 ] && [ -n "${FAKE_VERSION_FILE:-}" ]; then
  printf 'ZULIP_VERSION = "9.9"\n' > "$FAKE_VERSION_FILE"
fi
dest=""
if [ "$download" = 1 ]; then
  dest="./$base"
elif [ -n "$out" ]; then
  dest="$out"
fi
case "$base" in
  zulip-server-*.tar.gz)
    if [ -n "${FAKE_MARKERS:-}" ]; then : > "$FAKE_MARKERS/curl-download-called"; fi
    case "${FAKE_CURL_DOWNLOAD_MODE:-ok}" in
      partial)
        printf 'partial downloaded bytes\n' > "$dest"
        exit 22 ;;
      corrupt)
        printf 'corrupt downloaded bytes\n' > "$dest"
        exit 0 ;;
    esac
    cp "$FAKE_FIXTURES/$base" "$dest"
    exit 0 ;;
esac
if [ -n "$out" ]; then cp "$FAKE_FIXTURES/$base" "$out"; exit 0; fi
exit 0
EOF

cat > "$FAKEBIN/systemctl" <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *" --failed "*) exit 0 ;;
  *" is-failed "*) exit 1 ;;
  *" start "*) : > "$FAKE_MARKERS/backup-called" ;;
esac
exit 0
EOF

cat > "$FAKEBIN/sudo" <<'EOF'
#!/usr/bin/env bash
# Mock sudo for gateway tests only: drop -n and exec the command.
if [ "${1:-}" = "-n" ]; then shift; fi
exec "$@"
EOF

cat > "$UPDATE_CHECK" <<'EOF'
#!/usr/bin/env bash
: > "$FAKE_MARKERS/update-check-called"
exit 0
EOF

cat > "$MOCK_UPGRADE" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FAKE_MARKERS/upgrade-zulip-args"
: > "$FAKE_MARKERS/upgrade-zulip-called"
base="$(basename "$1")"
ver="$(printf '%s' "$base" | sed -n 's/^zulip-server-\(.*\)\.tar\.gz$/\1/p')"
printf 'ZULIP_VERSION = "%s"\n' "$ver" > "$FAKE_VERSION_FILE"
exit 0
EOF

cat > "$MOCK_HELPER" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_MARKERS/gateway-helper-args"
echo "mock helper started: $*"
if [ "${FAKE_HELPER_MODE:-sleep}" = fail ]; then
  echo "mock helper dying at launch" >&2
  exit 1
fi
sleep "${FAKE_HELPER_SLEEP:-2}"
echo "mock helper done"
EOF
chmod +x "$FAKEBIN/curl" "$FAKEBIN/systemctl" "$FAKEBIN/sudo" "$UPDATE_CHECK" "$MOCK_UPGRADE" "$MOCK_HELPER"

write_sums_good() {
  {
    printf '%s  zulip-server-latest.tar.gz\n' "$SHA34"
    printf '%s  zulip-server-13.4.tar.gz\n' "$SHA34"
    printf '%s  zulip-server-13.3.tar.gz\n' "$SHA33"
  } > "$FIXTURES/SHA256SUMS.txt"
}

FAKE_HELPER_MODE=sleep
FAKE_MUTATE_VERSION=0
FAKE_CURL_DOWNLOAD_MODE=ok
reset_sandbox() {
  rm -rf "$WORK" "$MARKERS"
  mkdir -p "$WORK" "$MARKERS"
  printf 'ZULIP_VERSION = "13.3"\n' > "$VERSION_FILE"
  printf 'Zulip 13.4 is available\n' > "$FLAG_FILE"
  : > "$REBOOT_FILE"
  : > "$GATEWAY_LOG"
  write_sums_good
  FAKE_HELPER_MODE=sleep
  FAKE_MUTATE_VERSION=0
  FAKE_CURL_DOWNLOAD_MODE=ok
}

run_helper() {
  local -a envs=(
    "PATH=$FAKEBIN:$PATH"
    "FAKE_FIXTURES=$FIXTURES"
    "FAKE_MARKERS=$MARKERS"
    "FAKE_VERSION_FILE=$VERSION_FILE"
    "FAKE_MUTATE_VERSION=$FAKE_MUTATE_VERSION"
    "FAKE_CURL_DOWNLOAD_MODE=$FAKE_CURL_DOWNLOAD_MODE"
    "ZULIP_UPGRADE_SAFE_WORKDIR=$WORK"
    "ZULIP_UPGRADE_SAFE_VERSION_FILE=$VERSION_FILE"
    "ZULIP_UPGRADE_SAFE_FLAG=$FLAG_FILE"
    "ZULIP_UPGRADE_SAFE_LOCK_FILE=$LOCK_FILE"
    "ZULIP_UPGRADE_SAFE_UPGRADE_SCRIPT=$MOCK_UPGRADE"
    "ZULIP_UPGRADE_SAFE_UPDATE_CHECK=$UPDATE_CHECK"
  )
  if [ "$EUID" -ne 0 ] && command -v unshare >/dev/null 2>&1; then
    unshare -Ur env "${envs[@]}" bash "$HELPER" "$@"
  else
    env "${envs[@]}" bash "$HELPER" "$@"
  fi
}

run_gateway() { # $1 = SSH_ORIGINAL_COMMAND value
  env \
    "PATH=$FAKEBIN:$PATH" \
    "FAKE_FIXTURES=$FIXTURES" \
    "FAKE_MARKERS=$MARKERS" \
    "FAKE_HELPER_MODE=$FAKE_HELPER_MODE" \
    "SSH_ORIGINAL_COMMAND=$1" \
    "ZULIP_GATEWAY_VERSION_FILE=$VERSION_FILE" \
    "ZULIP_GATEWAY_UPDATE_CHECK=$UPDATE_CHECK" \
    "ZULIP_GATEWAY_UPGRADE_HELPER=$MOCK_HELPER" \
    "ZULIP_GATEWAY_UPGRADE_LOG=$GATEWAY_LOG" \
    "ZULIP_GATEWAY_REBOOT_FILE=$REBOOT_FILE" \
    bash "$GATEWAY"
}

# --- Static checks -------------------------------------------------------------
bash -n "$GATEWAY"; expect_zero "gateway: bash -n" "$?" ""
bash -n "$HELPER"; expect_zero "helper: bash -n" "$?" ""
if command -v shellcheck >/dev/null 2>&1; then
  out="$(shellcheck "$GATEWAY" "$HELPER" 2>&1)"; st=$?
  expect_zero "shellcheck clean" "$st" "$out"
else
  printf 'skip shellcheck (not installed)\n'
fi
if [ "$EUID" -ne 0 ] && ! command -v unshare >/dev/null 2>&1; then
  bad "mock environment" "helper tests need unshare -Ur (or root) for the EUID check"
fi

# --- Helper: bound upgrade happy path ------------------------------------------
reset_sandbox
out="$(run_helper 13.3 13.4 "$SHA34" 2>&1)"; st=$?
expect_zero "helper bound: exit 0" "$st" "$out"
assert_contains "helper bound: bound target logged" "$out" "Bound target: zulip-server-13.4.tar.gz"
assert_contains "helper bound: checksum ok" "$out" "Checksum OK"
assert_file_contains "helper bound: installed version updated" "$VERSION_FILE" 'ZULIP_VERSION = "13.4"'
assert_file_contains "helper bound: exact tarball executed" "$MARKERS/upgrade-zulip-args" "$WORK/zulip-server-13.4.tar.gz"
assert_exists "helper bound: staged tarball moved into place" "$WORK/zulip-server-13.4.tar.gz"
assert_exists "helper bound: fresh download attempted" "$MARKERS/curl-download-called"
assert_no_staged_leftovers "helper bound: no staging temp left"
assert_exists "helper bound: backup ran" "$MARKERS/backup-called"
assert_not_exists "helper bound: update flag cleared" "$FLAG_FILE"
assert_exists "helper bound: update-check ran" "$MARKERS/update-check-called"

# --- Helper: administrator no-arg latest path preserved ------------------------
reset_sandbox
out="$(run_helper 2>&1)"; st=$?
expect_zero "helper latest: exit 0" "$st" "$out"
assert_contains "helper latest: resolves latest" "$out" "Latest tarball: zulip-server-13.4.tar.gz"
assert_file_contains "helper latest: installed version updated" "$VERSION_FILE" 'ZULIP_VERSION = "13.4"'

# --- Helper: stale FROM fails before backup/execution --------------------------
reset_sandbox
out="$(run_helper 13.2 13.4 "$SHA34" 2>&1)"; st=$?
expect_nonzero "helper stale FROM: refused" "$st" "$out"
assert_contains "helper stale FROM: message" "$out" "assessment is stale"
assert_not_exists "helper stale FROM: no backup" "$MARKERS/backup-called"
assert_not_exists "helper stale FROM: nothing executed" "$MARKERS/upgrade-zulip-called"
assert_file_contains "helper stale FROM: version unchanged" "$VERSION_FILE" 'ZULIP_VERSION = "13.3"'

# --- Helper: forward-only numeric FROM->TO (no downgrades) ---------------------
# Downgrade to a known old release, including the lexicographic trap
# 13.10 -> 13.9 (string order would wrongly allow it), numerically
# equal respellings, and a beyond-int64 component downgrade. All are
# refused at argument validation, before backup/download/execution.
for args in \
  "13.4 13.3 $SHA33" \
  "13.3 13.2 $FORGED_SHA" \
  "13.10 13.9 $FORGED_SHA" \
  "13.4 13.4.0 $SHA34" \
  "13.4.0 13.4 $SHA34" \
  "$HUGE_C $HUGE_D $FORGED_SHA"
do
  reset_sandbox
  # shellcheck disable=SC2086
  out="$(run_helper $args 2>&1)"; st=$?
  expect_nonzero "helper non-forward [$args]: refused" "$st" "$out"
  assert_contains "helper non-forward [$args]: message" "$out" "not numerically greater"
  assert_not_exists "helper non-forward [$args]: no backup" "$MARKERS/backup-called"
  assert_not_exists "helper non-forward [$args]: nothing executed" "$MARKERS/upgrade-zulip-called"
done

# A true forward step between beyond-int64 components passes the
# forward check (and then fails closed on the installed-version
# binding, whose fixture version is 13.3 -- not on the comparison).
reset_sandbox
out="$(run_helper "$HUGE_A" "$HUGE_B" "$FORGED_SHA" 2>&1)"; st=$?
expect_nonzero "helper huge forward: stops at version binding" "$st" "$out"
assert_contains "helper huge forward: stale message" "$out" "assessment is stale"
assert_not_contains "helper huge forward: not forward-refused" "$out" "not numerically greater"

# Numeric (not lexicographic) forward happy path: 13.9 -> 13.10.
reset_sandbox
printf 'ZULIP_VERSION = "13.9"\n' > "$VERSION_FILE"
{
  printf '%s  zulip-server-latest.tar.gz\n' "$SHA310"
  printf '%s  zulip-server-13.10.tar.gz\n' "$SHA310"
  printf '%s  zulip-server-13.9.tar.gz\n' "$SHA39"
} > "$FIXTURES/SHA256SUMS.txt"
out="$(run_helper 13.9 13.10 "$SHA310" 2>&1)"; st=$?
expect_zero "helper forward 13.9->13.10: exit 0" "$st" "$out"
assert_file_contains "helper forward 13.9->13.10: installed updated" "$VERSION_FILE" 'ZULIP_VERSION = "13.10"'
assert_file_contains "helper forward 13.9->13.10: exact tarball executed" "$MARKERS/upgrade-zulip-args" "$WORK/zulip-server-13.10.tar.gz"

# --- Helper: manifest digest differs from assessed digest ----------------------
reset_sandbox
{
  printf '%s  zulip-server-latest.tar.gz\n' "$FORGED_SHA"
  printf '%s  zulip-server-13.4.tar.gz\n' "$FORGED_SHA"
  printf '%s  zulip-server-13.3.tar.gz\n' "$SHA33"
} > "$FIXTURES/SHA256SUMS.txt"
out="$(run_helper 13.3 13.4 "$SHA34" 2>&1)"; st=$?
expect_nonzero "helper manifest mismatch: refused" "$st" "$out"
assert_contains "helper manifest mismatch: message" "$out" "assessed digest is $SHA34"
assert_not_exists "helper manifest mismatch: nothing executed" "$MARKERS/upgrade-zulip-called"

# --- Helper: manifest missing/duplicate target entry ---------------------------
reset_sandbox
printf '%s  zulip-server-13.3.tar.gz\n' "$SHA33" > "$FIXTURES/SHA256SUMS.txt"
out="$(run_helper 13.3 13.4 "$SHA34" 2>&1)"; st=$?
expect_nonzero "helper manifest missing target: refused" "$st" "$out"
assert_not_exists "helper manifest missing target: nothing executed" "$MARKERS/upgrade-zulip-called"

reset_sandbox
{
  printf '%s  zulip-server-13.4.tar.gz\n' "$SHA34"
  printf '%s  zulip-server-13.4.tar.gz\n' "$SHA33"
} > "$FIXTURES/SHA256SUMS.txt"
out="$(run_helper 13.3 13.4 "$SHA34" 2>&1)"; st=$?
expect_nonzero "helper manifest duplicate target: refused" "$st" "$out"
assert_not_exists "helper manifest duplicate: nothing executed" "$MARKERS/upgrade-zulip-called"

# --- Helper: corrupt pre-existing tarball is never executed --------------------
# Pre-existing mismatched cache keeps failing closed in place: it is
# not overwritten by a fresh download and not executed.
reset_sandbox
printf 'corrupt bytes\n' > "$WORK/zulip-server-13.4.tar.gz"
out="$(run_helper 13.3 13.4 "$SHA34" 2>&1)"; st=$?
expect_nonzero "helper corrupt tarball: refused" "$st" "$out"
assert_contains "helper corrupt tarball: message" "$out" "SHA256 mismatch"
assert_not_exists "helper corrupt tarball: nothing executed" "$MARKERS/upgrade-zulip-called"
assert_file_contains "helper corrupt tarball: cache left in place" "$WORK/zulip-server-13.4.tar.gz" "corrupt bytes"
assert_not_exists "helper corrupt tarball: no fresh download attempted" "$MARKERS/curl-download-called"

# --- Helper: failed/partial fresh download cannot poison retries ---------------
# curl writes partial bytes then fails: the staging temp is removed,
# the final tarball path is never created, and an immediate retry in
# the same workdir downloads cleanly and succeeds.
reset_sandbox
FAKE_CURL_DOWNLOAD_MODE=partial
out="$(run_helper 13.3 13.4 "$SHA34" 2>&1)"; st=$?
expect_nonzero "helper partial download: refused" "$st" "$out"
assert_not_exists "helper partial download: final tarball not created" "$WORK/zulip-server-13.4.tar.gz"
assert_no_staged_leftovers "helper partial download: staging temp cleaned"
assert_not_exists "helper partial download: nothing executed" "$MARKERS/upgrade-zulip-called"
assert_file_contains "helper partial download: version unchanged" "$VERSION_FILE" 'ZULIP_VERSION = "13.3"'

FAKE_CURL_DOWNLOAD_MODE=ok
out="$(run_helper 13.3 13.4 "$SHA34" 2>&1)"; st=$?
expect_zero "helper partial download retry: exit 0" "$st" "$out"
assert_exists "helper partial download retry: tarball in place" "$WORK/zulip-server-13.4.tar.gz"
assert_no_staged_leftovers "helper partial download retry: no staging temp left"
assert_file_contains "helper partial download retry: installed updated" "$VERSION_FILE" 'ZULIP_VERSION = "13.4"'

# --- Helper: corrupt fresh download is verified before atomic move -------------
# curl succeeds but delivers wrong bytes: hash check fails on the
# staging file, the final path is never created, nothing is executed,
# and a retry with good bytes succeeds.
reset_sandbox
FAKE_CURL_DOWNLOAD_MODE=corrupt
out="$(run_helper 13.3 13.4 "$SHA34" 2>&1)"; st=$?
expect_nonzero "helper corrupt download: refused" "$st" "$out"
assert_contains "helper corrupt download: message" "$out" "SHA256 mismatch"
assert_not_exists "helper corrupt download: final tarball not created" "$WORK/zulip-server-13.4.tar.gz"
assert_no_staged_leftovers "helper corrupt download: staging temp cleaned"
assert_not_exists "helper corrupt download: nothing executed" "$MARKERS/upgrade-zulip-called"

FAKE_CURL_DOWNLOAD_MODE=ok
out="$(run_helper 13.3 13.4 "$SHA34" 2>&1)"; st=$?
expect_zero "helper corrupt download retry: exit 0" "$st" "$out"
assert_exists "helper corrupt download retry: tarball in place" "$WORK/zulip-server-13.4.tar.gz"
assert_file_contains "helper corrupt download retry: installed updated" "$VERSION_FILE" 'ZULIP_VERSION = "13.4"'

# --- Helper: install changes during download -> refused before execution -------
reset_sandbox
FAKE_MUTATE_VERSION=1
out="$(run_helper 13.3 13.4 "$SHA34" 2>&1)"; st=$?
expect_nonzero "helper changed install: refused" "$st" "$out"
assert_contains "helper changed install: message" "$out" "changed to '9.9' during upgrade"
assert_not_exists "helper changed install: nothing executed" "$MARKERS/upgrade-zulip-called"

# --- Helper: lock contention serializes invocations ----------------------------
reset_sandbox
exec 8>"$LOCK_FILE"
flock -n 8
out="$(run_helper 13.3 13.4 "$SHA34" 2>&1)"; st=$?
exec 8>&-
expect_nonzero "helper lock held: refused" "$st" "$out"
assert_contains "helper lock held: message" "$out" "already running"
assert_not_exists "helper lock held: no backup" "$MARKERS/backup-called"
assert_not_exists "helper lock held: nothing executed" "$MARKERS/upgrade-zulip-called"

# --- Helper: malformed argument forms refused ----------------------------------
set -f
for args in \
  "latest" \
  "13.3" \
  "13.3 13.4" \
  "13.3 13.4 $SHA34 extra" \
  "../13.3 13.4 $SHA34" \
  "13.3 13/4 $SHA34" \
  "13.3 13.4 SHORT" \
  "13.3 13.4 $UPPER_SHA" \
  "13.3 13.4 $FORGED_SHA" \
  "13.3 13.3 $SHA34" \
  "13.03 13.4 $SHA34" \
  "13.3 13.04 $SHA34" \
  "013.3 13.4 $SHA34" \
  "13.3 13.4.01 $SHA34" \
  "00.3 13.4 $SHA34"
do
  reset_sandbox
  # shellcheck disable=SC2086
  out="$(run_helper $args 2>&1)"; st=$?
  expect_nonzero "helper bad args [$args]: refused" "$st" "$out"
  assert_not_exists "helper bad args [$args]: nothing executed" "$MARKERS/upgrade-zulip-called"
done
set +f
# Note: "13.3 13.4 $FORGED_SHA" above is refused at the manifest check in
# this fixture (manifest still publishes the real digest); the point is
# the forged digest can never reach execution.

# --- Gateway: read commands preserved ------------------------------------------
reset_sandbox
out="$(run_gateway probe 2>&1)"; st=$?
expect_zero "gateway probe: exit 0" "$st" "$out"
assert_contains "gateway probe: version" "$out" "version=13.3"
assert_contains "gateway probe: health" "$out" "health=200"
assert_contains "gateway probe: failed count" "$out" "failed=0"

reset_sandbox
out="$(run_gateway check 2>&1)"; st=$?
expect_zero "gateway check: exit 0" "$st" "$out"
assert_exists "gateway check: update-check ran" "$MARKERS/update-check-called"

reset_sandbox
printf 'line1\nline2 mock log\n' > "$GATEWAY_LOG"
out="$(run_gateway upgrade-log 2>&1)"; st=$?
expect_zero "gateway upgrade-log: exit 0" "$st" "$out"
assert_contains "gateway upgrade-log: shows log" "$out" "mock log"

# --- Gateway: qualified upgrade launches helper with exact binding ----------
reset_sandbox
out="$(run_gateway "upgrade 13.3 13.4 $SHA34" 2>&1)"; st=$?
expect_zero "gateway upgrade qualified: exit 0" "$st" "$out"
assert_eq "gateway upgrade qualified: prints started" "started" "$out"
assert_file_contains "gateway upgrade qualified: helper got FROM TO SHA256" "$MARKERS/gateway-helper-args" "13.3 13.4 $SHA34"
assert_file_contains "gateway upgrade qualified: helper output in log" "$GATEWAY_LOG" "mock helper started"

# --- Gateway: launch failure is visible (no "started", non-zero exit) -------
reset_sandbox
FAKE_HELPER_MODE=fail
out="$(run_gateway "upgrade 13.3 13.4 $SHA34" 2>&1)"; st=$?
expect_nonzero "gateway upgrade launch failure: refused" "$st" "$out"
assert_contains "gateway upgrade launch failure: message" "$out" "upgrade launch failed"
assert_not_contains "gateway upgrade launch failure: no started" "$out" "started"

# --- Gateway: unqualified/malformed upgrade and stray commands refused ------
set -f
for cmd in \
  "upgrade" \
  "upgrade 13.3" \
  "upgrade 13.3 13.4" \
  "upgrade 13.3 13.4 $SHA34 extra" \
  "upgrade ../13.3 13.4 $SHA34" \
  "upgrade 13.3 13/4 $SHA34" \
  "upgrade 13.3 13.4 NOTASHA" \
  "upgrade 13.3 13.4 $UPPER_SHA" \
  "upgrade 13.3 13.3 $SHA34" \
  "upgrade 13.4 13.3 $SHA33" \
  "upgrade 13.10 13.9 $FORGED_SHA" \
  "upgrade 13.4 13.4.0 $SHA34" \
  "upgrade 13.03 13.4 $SHA34" \
  "upgrade 13.3 13.04 $SHA34" \
  "upgrade 013.3 13.4 $SHA34" \
  "upgrade;rm -rf /" \
  "upgrade 13.3 13.4 $SHA34;rm" \
  "probe extra" \
  "check extra" \
  "upgrade-log extra" \
  "reboot" \
  ""
do
  reset_sandbox
  out="$(run_gateway "$cmd" 2>&1)"; st=$?
  expect_nonzero "gateway denied [$cmd]: refused" "$st" "$out"
  assert_not_contains "gateway denied [$cmd]: no started" "$out" "started"
  assert_not_exists "gateway denied [$cmd]: helper not called" "$MARKERS/gateway-helper-args"
done
set +f

printf '\n%d passed, %d failed\n' "$pass_count" "$fail_count"
[ "$fail_count" -eq 0 ]
