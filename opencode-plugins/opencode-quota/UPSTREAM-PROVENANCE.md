# Upstream source provenance

The TypeScript sources under `src/`, plus `tsconfig.json` and the four build
scripts under `.github/scripts/` (`clean-dist.mjs`, `copy-data.mjs`,
`prepare-tui-dist.mjs`, `build-gui.mjs`), are imported from the official
upstream repository <https://github.com/slkiser/opencode-quota> at tag
`v6.3.0`, commit `9e1b654c68b90b9f5760c7207086ee49fc368f8a`.
The local `copy-data.mjs` also preserves the CLI executable bit after builds.

- License: MIT — see `LICENSE` (unchanged, byte-identical to upstream).
- Package identity is unchanged: `package.json` (owned separately) keeps the
  name `@slkiser/opencode-quota` and the RPC identity; this is a maintained
  fork of that package, not a rename.
- The source retains three of the eight historical local patches from the
  prior `dist/` and shares quota-response parsing across both auth paths:
  - `src/lib/agy-cli-quota.ts` (new) — Antigravity CLI quota via
    `secret-tool`/`agy models` token refresh.
  - `src/providers/google-agy.ts` — `antigravity` model matching; OpenCode +
    CLI auth identity composition and merged CLI rows.
  - `src/lib/quota-providers-local.ts` — count-only `-calls` windows.
  - `src/lib/google-agy.ts` and `src/lib/types.ts` share quota-response parsing
    between the two auth paths without treating CLI credentials as OpenCode logins.
- The other five historical patches (`settings-schema`, `settings-file`,
  `settings-convert`, `lib-opencode-config-files`,
  `lib-opencode-config-editor`) only rewrote the `jsonc-parser` import to a
  private deep relative `node_modules` path. They are intentionally not
  ported: those five files keep upstream's public `jsonc-parser` import
  (byte-identical to upstream), which resolves under both Bun and Node
  against the published package; no settings semantics change.

Not imported (not needed to build): upstream `tests/`, `docs/`, workflows,
the other `.github/scripts/*` release/upstream-sync scripts, the root
`tui.ts` shim (`.github/scripts/prepare-tui-dist.mjs` writes `dist/tui.js`
directly), `pnpm-workspace.yaml`, and upstream `vite.config.ts` (the GUI
bundle builds with `configFile: false`; `vp check`/test setup is out of
scope). `src/data/modelsdev-pricing.min.json` is byte-identical to the
previously vendored `dist/data/modelsdev-pricing.min.json` and is copied
into `dist/` by `copy-data.mjs` at build time.
