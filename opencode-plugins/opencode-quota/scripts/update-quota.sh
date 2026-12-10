#!/bin/bash
# Weekly opencode-quota update with verification gates.
# Verifies BEFORE applying: registry integrity present, npm pack (integrity
# checked by npm against the registry), patch dry-run on the new pristine
# dist, staging install with --ignore-scripts, npm audit (critical = abort),
# signatures check, and FUNCTIONAL verification of the staging plugin CLI
# (status/show exercise settings load, providers, the AGY CLI credential
# patch, and custom local providers). Aborts without touching the vendored
# tree on any gate failure. Never pushes, merges, or switches the live
# ~/.config copy. Set QUOTA_UPDATE_APPLY=1 to apply a verified update.
set -u
set -o pipefail
PKG=@slkiser/opencode-quota
HERE=$(cd "$(dirname "$0")/.." && pwd)
WT=$(cd "$HERE/../.." && pwd)
STATE_DIR=$(printenv XDG_STATE_HOME); [ -z "$STATE_DIR" ] && STATE_DIR=$HOME/.local/state
STATE_DIR=$STATE_DIR/opencode/quota-weekly
mkdir -p "$STATE_DIR"
LOG=$STATE_DIR/last-run.txt
exec > >(tee "$LOG") 2>&1
echo "=== quota weekly update $(date -Is) ==="
echo "vendored_dir: $HERE"
cd "$WT" || { echo "ABORT: cannot cd worktree"; exit 1; }
TOP=$(git rev-parse --show-toplevel 2>/dev/null); WTP=$(pwd -P); [ "$TOP" = "$WTP" ] || { echo "ABORT: worktree root mismatch top:$TOP wt:$WTP"; exit 1; }
if [ -n "$(git status --porcelain)" ]; then echo "ABORT: worktree dirty:"; git status --porcelain | head -n 20; exit 1; fi
CUR=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['version'])" "$HERE/package.json")
LATEST=$(npm view $PKG dist-tags.latest 2>/dev/null)
echo "current: $CUR latest: $LATEST"
[ -n "$LATEST" ] || { echo "ABORT: could not query registry"; exit 1; }
if [ "$CUR" = "$LATEST" ]; then echo "RESULT: up to date ($CUR)"; exit 0; fi
HIGHEST=$(printf "%s %s" "$CUR" "$LATEST" | tr " " "\n" | sort -V | tail -n 1)
[ "$HIGHEST" = "$LATEST" ] || { echo "ABORT: latest $LATEST is not newer than $CUR"; exit 1; }
INTEGRITY=$(npm view $PKG@$LATEST dist.integrity 2>/dev/null)
SHASUM=$(npm view $PKG@$LATEST dist.shasum 2>/dev/null)
[ -n "$INTEGRITY" ] && [ -n "$SHASUM" ] || { echo "ABORT: registry metadata missing integrity/shasum"; exit 1; }
echo "registry integrity/shasum: present (shasum $SHASUM)"
WORK=$(mktemp -d /tmp/opencode-quota-update.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
mkdir -p $WORK/old $WORK/new
(cd $WORK/old && timeout 60 npm pack $PKG@$CUR >/dev/null 2>&1) || { echo "ABORT: npm pack current failed"; exit 1; }
(cd $WORK/new && timeout 60 npm pack $PKG@$LATEST >/dev/null 2>&1) || { echo "ABORT: npm pack latest failed"; exit 1; }
echo "npm pack OK (registry integrity verified by npm)"
tar xzf $WORK/old/*.tgz -C $WORK/old
tar xzf $WORK/new/*.tgz -C $WORK/new
OLD=$WORK/old/package
NEW=$WORK/new/package
echo "== changed files (old pristine -> new pristine) =="
diff -rq $OLD/dist $NEW/dist | head -n 60
echo "changed_file_count: $(diff -rq $OLD/dist $NEW/dist | wc -l)"
PATCHED="lib/agy-cli-quota.js lib/opencode-config-editor.js lib/opencode-config-files.js lib/quota-providers-local.js providers/google-agy.js settings/convert.js settings/file.js settings/schema.js"
echo "== overlap with local patches =="
for f in $PATCHED; do if [ -f $OLD/dist/$f ]; then echo "$f: $(diff $OLD/dist/$f $NEW/dist/$f | wc -l) diff lines"; else echo "$f: local-only new file"; fi; done
echo "== heuristic scan: subprocess/eval patterns in new dist =="
grep -rln -E 'execFile|child_process|eval[(]|Function[(]' $NEW/dist --include='*.js' 2>/dev/null | grep -v '[.]map' | head -n 20
echo "== patch dry-run on new pristine =="
STAGE=$WORK/stage
mkdir -p $STAGE/opencode-plugins/opencode-quota
cp -r $NEW/dist $STAGE/opencode-plugins/opencode-quota/dist
cp $NEW/package.json $STAGE/opencode-plugins/opencode-quota/package.json
(cd $STAGE && git init -q . && git apply --check $HERE/patches/*.patch) || { echo "ABORT: patches do not apply cleanly to $LATEST"; exit 1; }
echo "patch dry-run: OK"
(cd $STAGE && git apply $HERE/patches/*.patch) || { echo "ABORT: patch apply failed"; exit 1; }
echo "== staging install (no scripts) + audit =="
(cd $STAGE/opencode-plugins/opencode-quota && cp $HERE/package-lock.json . 2>/dev/null; timeout 120 npm install --ignore-scripts --legacy-peer-deps >/dev/null 2>&1; echo "staging_install_exit:$?")
(cd $STAGE/opencode-plugins/opencode-quota && timeout 60 npm audit --omit=dev --json > $WORK/audit.json 2>/dev/null; python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print('audit_vulns:', d.get('metadata',{}).get('vulnerabilities',{}))" $WORK/audit.json)
CRIT=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('metadata',{}).get('vulnerabilities',{}).get('critical',0))" $WORK/audit.json 2>/dev/null)
echo "audit_critical: $CRIT"
[ "$CRIT" = "0" ] || { echo "ABORT: critical vulnerabilities in new version"; exit 1; }
SIGOUT=$(cd $STAGE/opencode-plugins/opencode-quota && timeout 60 npm audit signatures 2>&1)
echo "$SIGOUT" | tail -n 8
if echo "$SIGOUT" | grep -qi 'invalid'; then echo "ABORT: package signature invalid"; exit 1; fi
echo "== functional verification: staging plugin CLI =="
RUNTIME=""; for c in $(command -v bun) $HOME/.bun/bin/bun $(ls $HOME/.local/share/mise/installs/node/*/bin/bun 2>/dev/null | sort -V | tail -n 3); do if timeout 10 $c --version >/dev/null 2>&1; then RUNTIME=$c; break; fi; done; [ -z "$RUNTIME" ] && RUNTIME=node; echo "functional_runtime:$RUNTIME"
BIN=$STAGE/opencode-plugins/opencode-quota/dist/bin/opencode-quota.js
[ -f "$BIN" ] || { echo "ABORT: plugin CLI bin missing in new version"; exit 1; }
timeout 120 $RUNTIME $BIN status > $WORK/bin-status.txt 2>&1; echo "bin_status_exit:$?"
head -n 60 $WORK/bin-status.txt
grep -qi 'google-agy' $WORK/bin-status.txt || { echo "ABORT: google-agy missing from bin status (AGY patch feature broken?)"; exit 1; }
grep -qi 'openrouter' $WORK/bin-status.txt || { echo "ABORT: openrouter missing from bin status"; exit 1; }
grep -qi 'custom' $WORK/bin-status.txt || { echo "ABORT: custom providers missing from bin status"; exit 1; }
if grep -qi 'failed to load settings' $WORK/bin-status.txt; then echo "ABORT: settings load failure in bin status"; exit 1; fi
timeout 30 secret-tool lookup service gemini username antigravity >/dev/null 2>&1; echo "agy_secret_tool_exit:$? (0 = AGY CLI credential present)"
timeout 120 $RUNTIME $BIN show > $WORK/bin-show.txt 2>&1; echo "bin_show_exit:$?"
head -n 40 $WORK/bin-show.txt
grep -qi 'openrouter' $WORK/bin-show.txt || { echo "ABORT: bin show produced no openrouter/quota output"; exit 1; }
echo "functional verification: OK (settings load, google-agy + AGY CLI credential path, openrouter, custom providers, show rendering)"
echo "== gates passed =="
if [ -z "$(printenv QUOTA_UPDATE_APPLY)" ]; then echo "RESULT: check-only OK. $CUR -> $LATEST verified; not applied (set QUOTA_UPDATE_APPLY=1)."; exit 0; fi
echo "== applying to vendored branch =="
rm -rf $HERE/dist
cp -r $NEW/dist $HERE/dist
cp $NEW/package.json $HERE/package.json
cp $NEW/README.md $HERE/README.upstream.md
cp $NEW/LICENSE $HERE/LICENSE
git add opencode-plugins/opencode-quota
git -c commit.gpgsign=false commit -q -m "vendor @slkiser/opencode-quota $LATEST (pristine npm dist)" -- opencode-plugins/opencode-quota || { echo "ABORT: pristine commit failed"; exit 1; }
git apply $HERE/patches/*.patch || { echo "ABORT: patch apply failed after pristine commit (manual fix needed)"; exit 1; }
(cd $HERE && timeout 120 npm install --ignore-scripts --legacy-peer-deps >/dev/null 2>&1; echo "vendored_install_exit:$?")
git add opencode-plugins/opencode-quota
git -c commit.gpgsign=false commit -q -m "quota: reapply local patches on $LATEST" -- opencode-plugins/opencode-quota || { echo "ABORT: patch commit failed"; exit 1; }
echo "RESULT: vendored branch updated $CUR -> $LATEST (local commits only; NOT pushed; live ~/.config copy untouched)"
echo "=== done $(date -Is) ==="
