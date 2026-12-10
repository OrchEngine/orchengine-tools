# opencode-quota (vendored, locally patched)

Upstream: `@slkiser/opencode-quota` 6.2.2 (https://github.com/slkiser/opencode-quota),
vendored from the npm tarball (`npm pack @slkiser/opencode-quota@6.2.2`): `dist/`,
`package.json`, `README.upstream.md`, `LICENSE`. `package-lock.json` is carried from
the previous live install. `node_modules/` is gitignored - run `npm install` here
before loading the plugin from this path.

Local patches (second commit on this branch; per-file patches in `patches/`):

- `lib/agy-cli-quota.js` (new): Antigravity CLI credential via
  `secret-tool lookup service gemini username antigravity`, with token refresh.
- `providers/google-agy.js`: recognize provider id `antigravity`, compose
  OpenCode + CLI auth identities, merge CLI-derived quota rows.
- `lib/quota-providers-local.js`: local-estimate custom-provider tweak.
- `settings/{convert,file,schema}.js`, `lib/opencode-config-{editor,files}.js`:
  small settings/config plumbing change (4 diff lines each).

## Update

1. `npm pack @slkiser/opencode-quota@<new>` into a staging dir.
2. Replace `dist/`, `package.json`, `README.upstream.md`, `LICENSE` in the
   pristine vendor commit (reset/recommit), then apply `patches/*.patch`.
3. `npm install` here; verify the `loading plugin` log line and AGY rows in
   `/quota_status` before registering the new path.

## Registration (not switched yet, 2026-12-10)

Live load still comes from `~/.config/opencode/plugins/opencode-quota/`. To switch:
add this directory's absolute path to the `plugin` array in
`~/.config/opencode/opencode.json` (like `opencode-antigravity-acp`) and remove
the `~/.config` copy so the plugin does not load twice.
