#!/usr/bin/env bash
# Forced-command gateway for the patch-worker SSH key.
# authorized_keys: command="/usr/local/bin/patch-worker-gateway",restrict
# The key can run ONLY these subcommands (matched on $SSH_ORIGINAL_COMMAND).
#
# Upgrade protocol (restricted key only):
#   upgrade FROM TO SHA256
# FROM and TO are canonical Zulip versions (e.g. 13.3, 13.4; no leading
# zeros) with TO numerically greater than FROM (forward-only); SHA256
# is the 64-char lowercase hex digest the caller assessed for
# zulip-server-TO.tar.gz. The helper re-validates all of this.
# An unqualified "upgrade" (meaning "latest") is REFUSED here: the
# restricted key must never trigger whatever happens to be latest at
# execution time, only the exact release the worker assessed.
# Administrators keep the no-argument latest path by running
# /usr/local/sbin/zulip-upgrade-safe directly on the VM (sudo).
# The read commands (probe/check/upgrade-log) take no extra arguments.
#
# Deployment source: install as /usr/local/bin/patch-worker-gateway
# (root-owned, 0755). The ZULIP_GATEWAY_* path overrides exist for the
# mock tests only; production leaves them unset, and sshd/sudo do not
# propagate client-supplied environment into this command.
set -u
set -f # no glob expansion when splitting the forced command below

VERSION_FILE="${ZULIP_GATEWAY_VERSION_FILE:-/home/zulip/deployments/current/version.py}"
UPDATE_CHECK="${ZULIP_GATEWAY_UPDATE_CHECK:-/usr/local/bin/zulip-update-check.sh}"
UPGRADE_HELPER="${ZULIP_GATEWAY_UPGRADE_HELPER:-/usr/local/sbin/zulip-upgrade-safe}"
UPGRADE_LOG="${ZULIP_GATEWAY_UPGRADE_LOG:-/root/zulip-upgrade-agent.log}"
REBOOT_FILE="${ZULIP_GATEWAY_REBOOT_FILE:-/var/run/reboot-required.pkgs}"

valid_version() {
  # Canonical only: no leading zeros (except a bare "0" component),
  # at least two components -- mirrors the helper exactly.
  [[ $1 =~ ^(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*))+$ ]]
}

valid_sha256() {
  [[ $1 =~ ^[0-9a-f]{64}$ ]]
}

version_lt() {
  # Exact numeric "less than" for canonical versions ($1 < $2), with
  # no arithmetic on component values (length, then first differing
  # digit), so arbitrarily long components cannot overflow. Missing
  # trailing components count as 0. Mirrors the helper exactly; the
  # helper's check is authoritative.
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

cmd="${SSH_ORIGINAL_COMMAND:-}"
deny() {
  echo "denied: $cmd" >&2
  exit 1
}

# Split the forced command into words (globbing disabled above). Every
# token is strictly validated below before it can reach sudo.
# shellcheck disable=SC2086
set -- $cmd
[ $# -ge 1 ] || deny
subcommand="$1"
shift

case "$subcommand" in
  probe)
    [ $# -eq 0 ] || deny
    printf 'version=%s\n' "$(sudo -n sed -n 's/^ZULIP_VERSION = "\([^"]*\)".*/\1/p' "$VERSION_FILE" | head -n1)"
    printf 'health=%s\n' "$(curl -s -m10 -o /dev/null -w '%{http_code}' -H 'Host: zulip.tail9bc211.ts.net' http://127.0.0.1/login/)"
    printf 'reboot=%s\n' "$(tr '\n' ',' < "$REBOOT_FILE" 2>/dev/null)"
    printf 'failed=%s\n' "$(systemctl --failed --no-legend --no-pager 2>/dev/null | wc -l)"
    ;;
  check)
    [ $# -eq 0 ] || deny
    exec sudo -n "$UPDATE_CHECK"
    ;;
  upgrade)
    # Strictly: upgrade FROM TO SHA256, nothing else. In particular the
    # bare word "upgrade" and any partial/malformed form are refused.
    if [ $# -ne 3 ]; then
      echo "denied: upgrade requires FROM TO SHA256" >&2
      exit 1
    fi
    from="$1"
    to="$2"
    sha256="$3"
    valid_version "$from" || deny
    valid_version "$to" || deny
    valid_sha256 "$sha256" || deny
    version_lt "$from" "$to" || deny
    # Launch the bound upgrade detached (so it survives this SSH session
    # and the caller can poll probe/upgrade-log), but make launch
    # failures visible: bash -c waits 1s and checks the helper pid is
    # still alive. A helper that cannot exec, or that exits immediately
    # (e.g. lock contention, instant validation failure), makes the
    # sudo command exit non-zero, so this gateway exits non-zero
    # WITHOUT printing "started". Positional params to bash -c:
    # $1=helper $2=FROM $3=TO $4=SHA256 $5=logfile. The log is appended
    # (>>) so a refused concurrent launch cannot clobber the log of a
    # running upgrade. Failures after a successful launch remain in
    # the log / upgrade-log, as before.
    if ! sudo -n bash -c 'setsid nohup "$1" "$2" "$3" "$4" >>"$5" 2>&1 </dev/null & pid=$!; sleep 1; kill -0 "$pid" 2>/dev/null' _ "$UPGRADE_HELPER" "$from" "$to" "$sha256" "$UPGRADE_LOG"; then
      echo "upgrade launch failed; see $UPGRADE_LOG on the VM" >&2
      exit 1
    fi
    echo started
    ;;
  upgrade-log)
    [ $# -eq 0 ] || deny
    exec sudo -n tail -n 30 "$UPGRADE_LOG"
    ;;
  *)
    deny
    ;;
esac
