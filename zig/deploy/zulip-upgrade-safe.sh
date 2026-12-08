#!/usr/bin/env bash
# One-command Zulip upgrade for orchengine-dev:
#   backup (to Oracle Object Storage) -> download + SHA256-verify ->
#   Zulip's own upgrade script -> healthcheck -> clear update flag.
# Deliberately NOT scheduled: a Zulip upgrade runs DB migrations and
# restarts the app; run it at a quiet hour and watch the output.
#
# Usage:
#   zulip-upgrade-safe                 administrator path: upgrade to the
#                                      latest release (unchanged behaviour)
#   zulip-upgrade-safe FROM TO SHA256  bound path (patch-worker/gateway):
#                                      upgrade ONLY if FROM and TO are
#                                      canonical versions with TO
#                                      numerically greater than FROM
#                                      (forward-only; no downgrades, no
#                                      numerically-equal respellings),
#                                      the installed version is exactly
#                                      FROM, the fresh SHA256SUMS
#                                      manifest still lists exactly
#                                      SHA256 for zulip-server-TO.tar.gz,
#                                      and the downloaded tarball
#                                      hashes to exactly SHA256. Any
#                                      mismatch fails closed before
#                                      anything is executed. Fresh
#                                      downloads are verified in a
#                                      same-directory staging temp file
#                                      and atomically renamed into
#                                      place only after the hash
#                                      matches, so a failed/partial
#                                      download cannot poison retries.
# Either way the whole run (backup through healthcheck) is serialized
# with flock: a concurrent invocation fails immediately instead of
# racing a running upgrade.
#
# Deployment source: install as /usr/local/sbin/zulip-upgrade-safe
# (root-owned, 0755). The ZULIP_UPGRADE_SAFE_* overrides exist for the
# mock tests only; production leaves them unset (the gateway launches
# this via sudo, which resets the environment).
set -euo pipefail

if [ "$EUID" -ne 0 ]; then
  echo "Run as root: sudo zulip-upgrade-safe" >&2
  exit 1
fi

WORKDIR="${ZULIP_UPGRADE_SAFE_WORKDIR:-/root/zulip-upgrade}"
SUMS_URL="${ZULIP_UPGRADE_SAFE_SUMS_URL:-https://download.zulip.com/server/SHA256SUMS.txt}"
UPGRADE_ZULIP="${ZULIP_UPGRADE_SAFE_UPGRADE_SCRIPT:-/home/zulip/deployments/current/scripts/upgrade-zulip}"
FLAG="${ZULIP_UPGRADE_SAFE_FLAG:-/var/lib/zulip/update-available.txt}"
VERSION_FILE="${ZULIP_UPGRADE_SAFE_VERSION_FILE:-/home/zulip/deployments/current/version.py}"
LOCK_FILE="${ZULIP_UPGRADE_SAFE_LOCK_FILE:-/root/zulip-upgrade.lock}"
UPDATE_CHECK="${ZULIP_UPGRADE_SAFE_UPDATE_CHECK:-/usr/local/bin/zulip-update-check.sh}"

# Fresh-download staging file (same directory as the final tarball);
# removed by the EXIT trap unless it was renamed into place.
staged_tarball=""
cleanup_staged_tarball() {
  if [ -n "$staged_tarball" ]; then
    rm -f -- "$staged_tarball"
  fi
}
trap cleanup_staged_tarball EXIT

valid_version() {
  # Canonical only: dot-separated decimal components with no leading
  # zeros (a component that is exactly "0" is allowed), at least two
  # components. Rejects e.g. 13.04, 013.3, 13.3.01.
  [[ $1 =~ ^(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*))+$ ]]
}

valid_sha256() {
  [[ $1 =~ ^[0-9a-f]{64}$ ]]
}

version_lt() {
  # Exact numeric "less than" for canonical versions ($1 < $2).
  # No arithmetic is ever done on component values, so components of
  # any length cannot overflow: with no leading zeros, a longer
  # component is numerically larger, and equal-length components are
  # decided by their first differing digit. Missing trailing
  # components count as 0 (so 13.4 and 13.4.0 compare equal).
  local IFS='.'
  local -a a_parts=() b_parts=()
  local i=0 j=0 n=0 a="" b="" ca="" cb="" oa=0 ob=0
  read -ra a_parts <<<"$1"
  read -ra b_parts <<<"$2"
  n=${#a_parts[@]}
  if [ ${#b_parts[@]} -gt "$n" ]; then
    n=${#b_parts[@]}
  fi
  for ((i = 0; i < n; i++)); do
    a="${a_parts[i]:-0}"
    b="${b_parts[i]:-0}"
    if [ "${#a}" -lt "${#b}" ]; then
      return 0
    fi
    if [ "${#a}" -gt "${#b}" ]; then
      return 1
    fi
    for ((j = 0; j < ${#a}; j++)); do
      ca="${a:j:1}"
      cb="${b:j:1}"
      if [ "$ca" != "$cb" ]; then
        printf -v oa '%d' "'$ca"
        printf -v ob '%d' "'$cb"
        [ "$oa" -lt "$ob" ]
        return
      fi
    done
  done
  return 1
}

# --- Arguments: no args = administrator latest; 3 args = bound upgrade.
# Anything else (including a bare word like "latest") is refused. The
# gateway validates too, but the helper re-validates independently.
mode=latest
expected_from=""
expected_to=""
expected_sha256=""
if [ $# -eq 3 ]; then
  mode=bound
  expected_from="$1"
  expected_to="$2"
  expected_sha256="$3"
  valid_version "$expected_from" || { echo "invalid FROM version: $expected_from" >&2; exit 1; }
  valid_version "$expected_to" || { echo "invalid TO version: $expected_to" >&2; exit 1; }
  valid_sha256 "$expected_sha256" || { echo "invalid SHA256 (want 64 lowercase hex chars): $expected_sha256" >&2; exit 1; }
  # Forward-only on the bound path: the restricted key must not be
  # able to request a downgrade to a known old release, nor a
  # numerically-equal respelling (13.4 -> 13.4.0). The administrator
  # no-arg latest path is unaffected.
  if ! version_lt "$expected_from" "$expected_to"; then
    echo "TO version $expected_to is not numerically greater than FROM version $expected_from; refusing (forward-only bound upgrade)." >&2
    exit 1
  fi
elif [ $# -ne 0 ]; then
  echo "Usage: $0 [FROM TO SHA256]" >&2
  echo "  no arguments:      upgrade to latest (administrator path)" >&2
  echo "  FROM TO SHA256:    bound upgrade to exactly that release" >&2
  exit 1
fi

# --- Serialize all upgrade work across invocations (worker or admin).
# fd 9 stays open (and locked) for the whole script.
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "Another Zulip upgrade is already running (lock: $LOCK_FILE); refusing to run concurrently." >&2
  exit 1
fi

read_current_version() {
  sed -n 's/^ZULIP_VERSION = "\([^"]*\)".*/\1/p' "$VERSION_FILE" | head -n1
}

# Bound path binds the expected current install: refuse before touching
# anything (not even the backup) if it differs from what was assessed.
current="$(read_current_version || true)"
if [ -z "$current" ]; then
  echo "could not read installed version from $VERSION_FILE" >&2
  exit 1
fi
if [ "$mode" = bound ] && [ "$current" != "$expected_from" ]; then
  echo "Installed version is $current, expected $expected_from; refusing bound upgrade (assessment is stale)." >&2
  exit 1
fi

echo "== [1/5] Zulip backup (Object Storage) =="
systemctl start zulip-backup.service
systemctl is-failed zulip-backup.service && { echo "Backup FAILED - aborting." >&2; exit 1; } || true
echo "Backup OK."

echo "== [2/5] Resolve target Zulip release =="
mkdir -p "$WORKDIR"
cd "$WORKDIR"
curl -fsSL -o SHA256SUMS.txt "$SUMS_URL"
if [ "$mode" = bound ]; then
  tarball="zulip-server-$expected_to.tar.gz"
  echo "Bound target: $tarball (installed $expected_from, assessed sha256 $expected_sha256)"
  # Fail closed if the fresh manifest does not contain exactly one
  # entry for the exact versioned tarball, or its digest differs from
  # the assessed digest. "latest" is never consulted on this path.
  manifest_count=$(awk -v f="$tarball" '$2 == f {count++} END {print count+0}' SHA256SUMS.txt)
  if [ "$manifest_count" != 1 ]; then
    echo "SHA256SUMS.txt has $manifest_count entries for $tarball (want exactly 1); refusing." >&2
    exit 1
  fi
  manifest_hash=$(awk -v f="$tarball" '$2 == f {print $1}' SHA256SUMS.txt)
  if [ "$manifest_hash" != "$expected_sha256" ]; then
    echo "SHA256SUMS entry for $tarball is $manifest_hash, assessed digest is $expected_sha256; refusing." >&2
    exit 1
  fi
  expected_hash="$expected_sha256"
else
  latest_hash=$(awk '$2=="zulip-server-latest.tar.gz"{print $1}' SHA256SUMS.txt)
  tarball=$(awk -v h="$latest_hash" '$1==h && $2!="zulip-server-latest.tar.gz"{print $2}' SHA256SUMS.txt | sort -V | tail -n1)
  if [ -z "$latest_hash" ] || [ -z "$tarball" ]; then
    echo "could not resolve latest Zulip release from SHA256SUMS.txt" >&2
    exit 1
  fi
  expected_hash="$latest_hash"
  echo "Latest tarball: $tarball"
fi

echo "== [3/5] Download + verify SHA256 =="
# A pre-existing tarball in $WORKDIR is verified in place and fails
# closed on mismatch (unchanged behaviour; an operator can remove it
# to force a fresh download). A fresh download is staged in a
# same-directory temp file, verified there, and only then atomically
# renamed to the final name -- so a failed, partial, or corrupt
# download never creates/poisons the final path and a plain retry
# re-downloads cleanly. The EXIT trap removes the staging file on
# any failure before the rename.
if [ -f "$tarball" ]; then
  verify_path="$tarball"
else
  staged_tarball="$(mktemp "./.${tarball}.tmp.XXXXXX")"
  curl -fsSL -o "$staged_tarball" "https://download.zulip.com/server/$tarball"
  verify_path="$staged_tarball"
fi
# Verify the exact versioned tarball itself against the expected digest
# (assessed digest on the bound path, manifest digest on the latest
# path) before it is executed below.
actual_hash=$(sha256sum "$verify_path" | awk '{print $1}')
if [ "$actual_hash" != "$expected_hash" ]; then
  echo "SHA256 mismatch for $tarball: computed $actual_hash, expected $expected_hash; refusing to execute." >&2
  exit 1
fi
if [ -n "$staged_tarball" ]; then
  mv "$staged_tarball" "$tarball"
  staged_tarball=""
fi
echo "Checksum OK. This will restart Zulip and may take a few minutes."

if [ "$mode" = bound ]; then
  # Re-check the bound current version immediately before execution:
  # nothing may have changed the install while backup/download ran.
  current="$(read_current_version || true)"
  if [ "$current" != "$expected_from" ]; then
    echo "Installed version changed to '$current' during upgrade (expected $expected_from); refusing to execute." >&2
    exit 1
  fi
fi

echo "== [4/5] Zulip upgrade (its own script; migrations included) =="
"$UPGRADE_ZULIP" "$WORKDIR/$tarball"

echo "== [5/5] Healthcheck =="
sleep 3
ok=0
for url in \
  "http://127.0.0.1/login/" \
  "https://zulip.tail9bc211.ts.net/login/"; do
  if curl -fsS --max-time 15 -H "Host: zulip.tail9bc211.ts.net" "$url" >/dev/null 2>&1; then
    echo "Healthcheck OK via $url"
    ok=1
    break
  fi
done
if [ "$ok" != 1 ]; then
  echo "WARNING: healthcheck endpoints did not answer. Check: sudo journalctl -u zulip* -n 100" >&2
  echo "Backup from step 1 is in Oracle Object Storage (daily/ prefix)." >&2
  exit 1
fi
rm -f "$FLAG"
"$UPDATE_CHECK" || true
echo "Zulip upgrade complete."
