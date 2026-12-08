# VM shell deployment sources (reviewable)

These are the source copies of the two root-owned scripts on the
orchengine-dev VM:

| Source in this directory     | Installed as                        | Mode |
| ---------------------------- | ----------------------------------- | ---- |
| `patch-worker-gateway.sh`    | `/usr/local/bin/patch-worker-gateway` | 0755 root |
| `zulip-upgrade-safe.sh`      | `/usr/local/sbin/zulip-upgrade-safe`  | 0755 root |

The restricted patch-worker SSH key uses the gateway as its forced
command (`authorized_keys`: `command="/usr/local/bin/patch-worker-gateway",restrict`).

> Deployment itself (copying these files to the VM, sudoers) is a
> separate, explicitly approved step. Before deploying, verify the
> VM sudoers rules still permit the gateway's `sudo -n bash -c …`
> launch of the helper with its three bound arguments.

## Protocol

Read commands (unchanged, no extra arguments allowed):

- `probe` → `version=…`, `health=…`, `reboot=…`, `failed=…`
- `check` → runs `zulip-update-check.sh`
- `upgrade-log` → last 30 lines of `/root/zulip-upgrade-agent.log`

Upgrade (restricted key) — **exactly** this form, strictly validated
in both the gateway and the helper:

```
upgrade FROM TO SHA256
```

- `FROM`/`TO`: canonical Zulip versions matching
  `^(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*))+$` (no leading zeros), with `TO`
  **numerically greater** than `FROM` (forward-only: downgrades to a
  known old release and numerically-equal respellings such as
  `13.4 -> 13.4.0` are refused). The numeric comparison is exact
  component-wise arithmetic-free comparison (longer component wins,
  then first differing digit; missing trailing components count as
  0), so arbitrarily long components cannot overflow.
- `SHA256`: 64 lowercase hex chars — the digest the worker assessed
  for `zulip-server-TO.tar.gz`

An unqualified `upgrade` is refused on the restricted key. The helper
(re-)validates, then fails closed unless all of the following hold:
the installed version is exactly `FROM` (checked before the backup
and again immediately before execution), a fresh `SHA256SUMS.txt`
contains exactly one entry for `zulip-server-TO.tar.gz` with a digest
equal to `SHA256`, and the tarball that will be executed hashes to
exactly `SHA256`. The helper then runs Zulip's own upgrade script,
healthchecks, and clears the update flag as before.

Fresh downloads are staged in a same-directory temp file
(`.${tarball}.tmp.XXXXXX` in the upgrade workdir), hash-verified
there, and only then atomically renamed to the final tarball name;
a failed, partial, or corrupt download is removed and never creates
the final path, so a retry re-downloads cleanly instead of being
poisoned by a partial cache file. A pre-existing cache tarball that
does not match the expected digest still fails closed in place
(remove it manually to force a fresh download).

The administrator path is preserved: `sudo zulip-upgrade-safe` with
**no arguments** upgrades to the latest release, exactly as before.
Both paths hold an flock (`/root/zulip-upgrade.lock`) for the whole
run, so concurrent invocations (worker or administrator) are refused
instead of racing. A launch whose helper dies immediately (exec
failure, lock contention, instant validation failure) makes the
gateway exit non-zero without printing `started`.

## Tests

```sh
bash zig/deploy/test-shell-scripts.sh
```

Mock-only: stubbed `curl`/`systemctl`/`sudo`, locally generated
tarball fixtures with real digests, sandbox paths via the scripts'
`ZULIP_*` overrides, and `unshare -Ur` for the helper's root check.
No production paths, network, systemd, or credentials are touched.
