#!/bin/bash
# quota-verify-features.sh -- functional verification of a STAGED
# opencode-quota package using isolated fixtures only (no live credentials,
# no network, no live config). Source this file, then call:
#
#   quota_verify_features "$staged_package_dir" "$WORK"
#
# $staged_package_dir is a staged package tree (dist/, package.json and an
# already-installed node_modules, e.g. from `npm install --ignore-scripts`
# in staging; this helper never installs anything). $WORK is a caller-owned
# scratch directory; artifacts are kept
# under $WORK/quota-verify/ and must not pre-exist.
#
# Returns 0 when every check passes, 1 otherwise. It never exits the caller's
# shell and sets no options.
#
# What is verified (candidate code runs ONLY inside a bwrap sandbox with a
# fresh network namespace, a scrubbed environment and fixture HOME/config/
# state; if bwrap or a JS runtime is unavailable the helper fails closed and
# nothing of the candidate is executed):
#   - AGY CLI auth: fake `secret-tool` credential parsing (valid / missing /
#     garbage), CLI auth identity derivation, exact lookup arguments.
#   - AGY quota rows: fixture quota summary through a stubbed global fetch
#     (bucket ordering/dedup/filtering, token refresh via fake `agy models`,
#     401 refresh+retry, login_expired without leaking the token, empty
#     summary error), plus the real provider row mapping through
#     googleAgyProvider.fetch().
#   - Settings: fixture settings.jsonc loads issue-free (JSONC comments,
#     v6, defaults fill, custom providers validate, save round-trip keeps
#     comments), schema provider ids, custom-provider validation rejects
#     duplicates / built-in collisions / the reserved aggregate id.
#   - Custom providers: the locally patched local-estimate "-calls" window
#     (count-only row, absent until called) via injected message reads.
#   - A real store check that writes the snapshot file, then the actual CLI
#     (`status`, `status --json`, `show`, `show --json`) in the sandbox
#     against fake fetch/secret-tool/pricing=bundled. `show --json` output
#     is asserted against the Rune consumer contract (version 3 export,
#     providers[pid].status/entries with numeric percentRemaining, name,
#     window label, resetAt in unix seconds).
#   - Server/RPC (the native Rune path): dist/index.js loads with the
#     staged runtime peers, the default plugin setup() runs against a fake
#     host ctx, and the captured RPC handlers are invoked -- snapshot,
#     refresh (manual), status, settings, saveSettings, settingsSchema,
#     notices, noticeList, usage -- with every output validated against
#     the candidate's own Standard Schema output contract (dist/rpc.js)
#     and the snapshot rows asserted in the shape Rune normalizes
#     (providerId/label/rows with window ids, percentRemaining, ISO
#     resetsAt, okAtMs). The `changed` event declaration and the captured
#     emit payload are checked the same way. downloadPrices is
#     schema-checked only (invoking it would do a real price download).
#   - Static retention checks for the local AGY and custom-provider additions.
#
# Runtime: Bun matches the OpenCode server and Rune's CLI fallback. Without
# Bun the helper fails closed. Fixture
# commands on PATH are fake `secret-tool` and `agy` shims; all tokens/keys/
# URLs are inert fixture values.
#
# Limitations: bun-vs-node differences outside the CLI paths exercised here
# are not covered; the TUI entry point is not loaded (the CLI, settings,
# provider modules and the server plugin setup/RPC handlers are, against a
# fake host ctx -- not a real OpenCode host); wall-clock dependent
# behaviour is pinned to fixture timestamps where it matters.

_QVF_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)" || _QVF_SCRIPT_DIR=""

_qvf_fail() {
	echo "quota-verify: FAIL: $*" >&2
	return 1
}

_qvf_sandbox_run() (
	# _QVF_SANDBOX_BASE (set by quota_verify_features) holds the bwrap args.
	local _t="$1"
	shift
	ulimit -f 16384 || return 1
	timeout "$_t" bwrap "${_QVF_SANDBOX_BASE[@]}" "$@"
)

_qvf_abs_bin() {
	local _d
	_d="$(cd "$(dirname "$1")" 2>/dev/null && pwd -P)" || return 1
	printf '%s/%s' "$_d" "$(basename "$1")"
}

_qvf_resolve_runtime() {
	# Sets _QVF_RUNTIME (absolute host path), _QVF_RUNTIME_KIND, _QVF_RUNTIME_PREFIX.
	# Bun is required (see header): plain node cannot load the candidate's
	# settings/provider modules, so a node fallback would fail a good
	# candidate for a candidate-independent reason. Fail closed instead.
	_QVF_RUNTIME=""
	_QVF_RUNTIME_KIND=""
	local _c
	for _c in "${HOME:-}"/.local/share/mise/installs/node/*/bin/bun; do
		[ -x "$_c" ] || continue
		if timeout 10 "$_c" --version >/dev/null 2>&1; then
			_QVF_RUNTIME="$_c"
			_QVF_RUNTIME_KIND="bun"
			break
		fi
	done
	if [ -z "$_QVF_RUNTIME" ]; then
		_c="$(command -v bun 2>/dev/null)" || _c=""
		if [ -n "$_c" ] && timeout 10 "$_c" --version >/dev/null 2>&1; then
			_QVF_RUNTIME="$_c"
			_QVF_RUNTIME_KIND="bun"
		fi
	fi
	[ -n "$_QVF_RUNTIME" ] || return 1
	_QVF_RUNTIME="$(_qvf_abs_bin "$_QVF_RUNTIME")" || return 1
	local _bindir
	_bindir="$(dirname "$_QVF_RUNTIME")"
	_QVF_RUNTIME_PREFIX="$(dirname "$_bindir")"
	return 0
}

quota_verify_features() {
	local _staged="${1:-}" _work="${2:-}"
	if [ "$#" -ne 2 ] || [ -z "$_staged" ] || [ -z "$_work" ]; then
		echo "quota-verify: FAIL: usage: quota_verify_features \"\$staged_package_dir\" \"\$WORK\"" >&2
		return 1
	fi
	[ -d "$_staged" ] || { _qvf_fail "staged package dir not found: $_staged"; return 1; }
	mkdir -p "$_work" 2>/dev/null || { _qvf_fail "cannot create WORK dir: $_work"; return 1; }
	local _staged_abs _work_abs
	_staged_abs="$(cd "$_staged" 2>/dev/null && pwd -P)" || { _qvf_fail "cannot resolve staged dir: $_staged"; return 1; }
	_work_abs="$(cd "$_work" 2>/dev/null && pwd -P)" || { _qvf_fail "cannot resolve WORK dir: $_work"; return 1; }
	local _vwork="$_work_abs/quota-verify"
	if [ -e "$_vwork" ]; then
		_qvf_fail "artifact dir already exists (pass a fresh WORK): $_vwork"
		return 1
	fi

	local _fixtures="$_QVF_SCRIPT_DIR/fixtures"
	if [ -z "$_QVF_SCRIPT_DIR" ] || [ ! -f "$_fixtures/harness.mjs" ] || [ ! -f "$_fixtures/fake-fetch.mjs" ] || [ ! -f "$_fixtures/check-outputs.py" ]; then
		_qvf_fail "fixtures not found next to this helper (expected $_fixtures); source quota-verify-features.sh from the vendored checkout"
		return 1
	fi

	# --- tool/environment probes: fail closed before any candidate code runs ---
	local _tool
	for _tool in bwrap timeout python3 dirname basename readlink cp mkdir chmod grep sort head tail cat rm ls; do
		command -v "$_tool" >/dev/null 2>&1 || { _qvf_fail "required tool unavailable: $_tool (refusing to run candidate outside the verified sandbox)"; return 1; }
	done
	_qvf_resolve_runtime || { _qvf_fail "no usable Bun runtime"; return 1; }
	local _runtime_name
	_runtime_name="$(basename "$_QVF_RUNTIME")"
	echo "quota-verify: staged=$_staged_abs"
	echo "quota-verify: runtime=$_QVF_RUNTIME ($_QVF_RUNTIME_KIND), bwrap=$(command -v bwrap)"

	# --- staged package sanity (data-only reads on the host) ---
	if ! python3 - "$_staged_abs/package.json" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception as exc:
    print(f"cannot parse package.json: {exc}", file=sys.stderr)
    sys.exit(1)
if d.get("name") != "@slkiser/opencode-quota" or not d.get("version"):
    print(f"unexpected package: name={d.get('name')!r} version={d.get('version')!r}", file=sys.stderr)
    sys.exit(1)
PY
	then
		_qvf_fail "staged package.json is not @slkiser/opencode-quota with a version"
		return 1
	fi
	local _f
	for _f in dist/bin/opencode-quota.js dist/index.js dist/plugin.js dist/rpc.js dist/lib/agy-cli-quota.js dist/providers/google-agy.js dist/lib/quota-providers-local.js dist/settings/file.js dist/settings/schema.js dist/settings/convert.js dist/lib/opencode-config-files.js dist/lib/opencode-config-editor.js; do
		[ -f "$_staged_abs/$_f" ] || { _qvf_fail "staged package missing $_f"; return 1; }
	done
	[ -f "$_staged_abs/node_modules/jsonc-parser/package.json" ] || {
		_qvf_fail "staged package dependencies are missing; run 'npm ci --ignore-scripts' before the fixtures"
		return 1
	}
	# Static retention checks for local patches a tolerant runtime might mask.
	local _marker_file _marker_text
	while IFS='|' read -r _marker_file _marker_text; do
		[ -n "$_marker_file" ] || continue
		grep -Fq -- "$_marker_text" "$_staged_abs/$_marker_file" 2>/dev/null || {
			_qvf_fail "local patch marker '$_marker_text' missing in $_marker_file (candidate lost a local patch, or upstream restructured -- update src/ and this verifier together; patches/ is historical)"
			return 1
		}
	done <<'MARKERS'
dist/lib/agy-cli-quota.js|secret-tool
dist/lib/agy-cli-quota.js|antigravity
dist/providers/google-agy.js|agy_cli_auth
dist/providers/google-agy.js|hasAgyCliAuth
dist/lib/quota-providers-local.js|-calls
MARKERS
	echo "quota-verify: staged package sanity + local-patch markers OK"

	# --- assemble the fixture tree (host side; copies only, nothing executes) ---
	mkdir -p "$_vwork/fixture-src" "$_vwork/fake-state" "$_vwork/out" \
		"$_vwork/home/.config/opencode" "$_vwork/home/.local/bin" \
		"$_vwork/home/.local/share" "$_vwork/home/.local/state" "$_vwork/home/.cache" \
		"$_vwork/fixture-src/project/.git" || { _qvf_fail "cannot create verifier dirs under $_vwork"; return 1; }
	cp -r "$_fixtures/." "$_vwork/fixture-src/" || { _qvf_fail "cannot copy fixtures"; return 1; }
	chmod +x "$_vwork/fixture-src/fake-bin/secret-tool" "$_vwork/fixture-src/fake-bin/agy" || { _qvf_fail "cannot chmod fixture commands"; return 1; }
	cp -r "$_vwork/fixture-src/config/." "$_vwork/home/.config/opencode/" || { _qvf_fail "cannot assemble fixture config"; return 1; }
	cp "$_vwork/fixture-src/fake-bin/agy" "$_vwork/home/.local/bin/agy" || { _qvf_fail "cannot assemble fixture HOME agy shim"; return 1; }
	chmod +x "$_vwork/home/.local/bin/agy" || { _qvf_fail "cannot chmod HOME agy shim"; return 1; }

	# --- bwrap sandbox definition (no network namespace, scrubbed env) ---
	local -a _base
	_base=(--unshare-user --unshare-net --unshare-pid --unshare-uts --new-session --die-with-parent)
	if [ -d /usr ]; then
		_base+=(--ro-bind /usr /usr)
	fi
	local _d _tgt
	for _d in bin lib lib64 sbin; do
		if [ -L "/$_d" ]; then
			_tgt="$(readlink "/$_d")"
			_base+=(--symlink "$_tgt" "/$_d")
		elif [ -d "/$_d" ]; then
			_base+=(--ro-bind "/$_d" "/$_d")
		fi
	done
	_base+=(--dir /node --ro-bind "$_QVF_RUNTIME_PREFIX" /node
		--dir /pkg --ro-bind "$_staged_abs" /pkg
		--dir /work
		--ro-bind "$_vwork/fixture-src" /work/fixture-src
		--bind "$_vwork/home" /work/home
		--bind "$_vwork/fake-state" /work/fake-state
		--dev /dev --proc /proc --tmpfs /tmp
		--clearenv
		--setenv PATH "/work/fixture-src/fake-bin:/node/bin:/usr/bin:/bin"
		--setenv HOME "/work/home"
		--setenv XDG_CONFIG_HOME "/work/home/.config"
		--setenv XDG_DATA_HOME "/work/home/.local/share"
		--setenv XDG_STATE_HOME "/work/home/.local/state"
		--setenv XDG_CACHE_HOME "/work/home/.cache"
		--setenv OPENCODE_CONFIG_DIR "/work/home/.config/opencode"
		--setenv OPENCODE_CONFIG_PROJECT_DISABLE "1"
		--setenv OPENCODE_DB ":memory:"
		--setenv FIXTURE_DATA_DIR "/work/fixture-src/data"
		--setenv FAKE_STATE_DIR "/work/fake-state"
		--setenv FAKE_SECRET_MODE "valid"
		--setenv FAKE_AGY_HTTP_MODE "ok"
		--setenv FIXTURE_CUSTOM_API_KEY "fixture-custom-key-not-real"
		--setenv LC_ALL "C.UTF-8")
	_QVF_SANDBOX_BASE=("${_base[@]}")

	# A reserved host would fail on the host too; verify the namespace itself.
	local host_net sandbox_net
	host_net=$(readlink /proc/self/ns/net) || return 1
	if ! sandbox_net=$(_qvf_sandbox_run 20 -- readlink /proc/self/ns/net 2>"$_vwork/out/probe.log") ||
		[ -z "$sandbox_net" ] || [ "$sandbox_net" = "$host_net" ]; then
		_qvf_fail "bwrap isolation probe failed (user/network namespaces unavailable?); refusing to run candidate unsandboxed. Probe log: $_vwork/out/probe.log"
		cat "$_vwork/out/probe.log" >&2 2>/dev/null
		return 1
	fi
	echo "quota-verify: bwrap isolation probe OK (no network in sandbox)"

	# --- harness: in-process module seams (AGY, settings, custom, snapshot) ---
	local _rc
	_qvf_sandbox_run 120 --chdir /work/fixture-src/project \
		--setenv QVF_STAGED /pkg \
		-- "/node/bin/$_runtime_name" /work/fixture-src/harness.mjs \
		>"$_vwork/out/harness.log" 2>&1
	_rc=$?
	if [ "$_rc" -ne 0 ]; then
		_qvf_fail "fixture harness failed (exit $_rc); full log: $_vwork/out/harness.log"
		tail -n 80 "$_vwork/out/harness.log" >&2 2>/dev/null
		return 1
	fi
	grep -q '^HARNESS-RESULT pass$' "$_vwork/out/harness.log" || { _qvf_fail "harness did not report pass; log: $_vwork/out/harness.log"; return 1; }
	echo "quota-verify: harness OK ($(grep -c '^HARNESS-OK ' "$_vwork/out/harness.log" 2>/dev/null) checks; log: $_vwork/out/harness.log)"

	# --- CLI runs in the sandbox (fake fetch preload, fixture env) ---
	local -a _cli_pre=(--preload /work/fixture-src/fake-fetch.mjs)
	local _bin="/pkg/dist/bin/opencode-quota.js"
	_qvf_sandbox_run 120 --chdir /work/fixture-src/project -- \
		"/node/bin/$_runtime_name" "${_cli_pre[@]}" "$_bin" status \
		>"$_vwork/out/status.txt" 2>&1
	_rc=$?
	[ "$_rc" -eq 0 ] || { _qvf_fail "CLI 'status' failed (exit $_rc); log: $_vwork/out/status.txt"; head -n 40 "$_vwork/out/status.txt" >&2 2>/dev/null; return 1; }
	_qvf_sandbox_run 120 --chdir /work/fixture-src/project -- \
		"/node/bin/$_runtime_name" "${_cli_pre[@]}" "$_bin" status --json \
		>"$_vwork/out/status.json" 2>&1
	_rc=$?
	[ "$_rc" -eq 0 ] || { _qvf_fail "CLI 'status --json' failed (exit $_rc); log: $_vwork/out/status.json"; head -n 40 "$_vwork/out/status.json" >&2 2>/dev/null; return 1; }
	_qvf_sandbox_run 120 --chdir /work/fixture-src/project -- \
		"/node/bin/$_runtime_name" "${_cli_pre[@]}" "$_bin" show \
		>"$_vwork/out/show.txt" 2>&1
	_rc=$?
	[ "$_rc" -eq 0 ] || { _qvf_fail "CLI 'show' failed (exit $_rc); log: $_vwork/out/show.txt"; head -n 40 "$_vwork/out/show.txt" >&2 2>/dev/null; return 1; }
	_qvf_sandbox_run 120 --chdir /work/fixture-src/project -- \
		"/node/bin/$_runtime_name" "${_cli_pre[@]}" "$_bin" show --json \
		>"$_vwork/out/show.json" 2>&1
	_rc=$?
	[ "$_rc" -eq 0 ] || { _qvf_fail "CLI 'show --json' failed (exit $_rc); log: $_vwork/out/show.json"; head -n 40 "$_vwork/out/show.json" >&2 2>/dev/null; return 1; }
	echo "quota-verify: CLI status/show runs OK (sandboxed, fixture network only)"

	# --- output assertions (host side, data-only) ---
	if ! python3 "$_fixtures/check-outputs.py" "$_vwork/out" "$_vwork/fake-state/fetch.log"; then
		_qvf_fail "captured CLI outputs failed assertions (see above); artifacts: $_vwork/out"
		return 1
	fi

	echo "quota-verify: PASS (AGY CLI auth/rows, settings, custom providers, Rune show --json + server RPC snapshot/refresh/status/settings; all sandboxed with fixtures, no live credentials/network)"
	echo "quota-verify: artifacts: $_vwork/out (harness.log, status.txt, status.json, show.txt, show.json), fixture state: $_vwork/fake-state, fixture HOME: $_vwork/home"
	return 0
}
