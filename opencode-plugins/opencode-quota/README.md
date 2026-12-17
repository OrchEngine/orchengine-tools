# OpenCode Quota

This repository maintains its own copy of
[`@slkiser/opencode-quota`](https://github.com/slkiser/opencode-quota), based on
[`v6.3.0`](https://github.com/slkiser/opencode-quota/tree/9e1b654c68b90b9f5760c7207086ee49fc368f8a)
under the MIT license. Changes go into `src/`; `npm run build` produces the `dist/` entry
points used by the CLI, OpenCode server, TUI, and Desktop. The npm package
name and server RPC ID are retained for compatibility with existing
registrations and the [Rune companion](../opencode-quota-rune/).

Our source includes the Antigravity CLI credential and quota integration
and the custom-provider call counts. Settings use the public `jsonc-parser`
API with comment-preserving edits. `patches/` records the historical changes
to the upstream distribution; [source provenance](UPSTREAM-PROVENANCE.md)
identifies which changes live in the maintained source.

## Dependencies and updates

`package.json` lists the packages we choose directly; `package-lock.json`
pins those packages and their transitive dependencies. Runtime dependencies
include the official OpenCode SDK, OpenTUI and Solid for the UI, Microsoft's
`jsonc-parser` for comment-preserving settings edits, and OpenTelemetry for
metrics. Build tooling is separate from runtime dependencies.

[Our GitHub workflow](../../.github/workflows/quota.yml) runs every Thursday
at 17:17 UTC and can be run manually from `main`. The repository's
[`update-dependencies.mjs`](scripts/update-dependencies.mjs) selects stable
versions from the public npm registry, keeps direct pins exact, and refreshes
transitive dependencies within the allowed ranges. Automatic updates stay on
the current major (and the current minor for `0.x`). OpenCode SDK packages
and the two OpenTUI packages advance in lockstep within their respective groups.

CI requires SHA-512-pinned public npm tarballs, verifies registry signatures,
and blocks high or critical advisories. It builds the plugin without network
access and tests the CLI, server RPC, and Rune companion with fixtures. When
there's no update, it verifies the current lockfile and checked-in build.
Regular PRs touching the plugin or Rune run those same checks.

Only a passing candidate can open a PR, and its diff is limited to
`package.json`, `package-lock.json`, and `dist/`. If a dependency PR is already
open, the workflow leaves it for review. GitHub Actions must be allowed to
create pull requests in the repository settings. The PR links to its completed
verification run; a maintainer can approve the separate PR checks in GitHub.
Review and merge are manual, and the workflow does not deploy to a live
OpenCode or Rune installation.

Run the same checks locally from this directory with `bash scripts/verify.sh`.
It installs and builds in a temporary directory and checks that the result
matches the checked-in `dist/`.
To test a candidate locally, run `node scripts/update-dependencies.mjs` in a
clean worktree, then pass a new absolute output directory to `verify.sh`. The
script writes the rebuilt `dist/` to that directory only after verification
passes. These checks need Linux, Bubblewrap, Bun, and Python 3 in addition to
Node.js and npm, and they expect the repository layout with
`../opencode-quota-rune/` next to this directory.

## Allowance: what each model costs the subscription

The usage window's **Allowance** view (and `opencode-quota allowance [--json]`) reports, per
subscription pool and model, the effective multiplier: plan dollars consumed per API-priced
dollar. Every new quota snapshot appends its percent rows to a local timeline
(`allowance-history.jsonl` beside the snapshot file); intervals where one model accounts for
almost all of a pool's usage attribute that interval's burn to it. One percent of a pool's
monthly window is worth `planPrice / 100`; shorter windows are calibrated against it. Lower is
cheaper, and a step change in a model's multiplier is flagged as a likely price increase.

Plan prices are yours to record in `allowance-plans.json` in the same state directory:
`{ "defaults": { "<providerId>": 20 }, "accounts": { "<providerId>|<account>": 20 } }`
(monthly USD). An OpenAI login naming a Plus plan defaults to $20 without an entry. Pools with
no price still show percent-per-API-dollar rates. Readings older than 60 days expire.
`node scripts/test-allowance.mjs` (after `npm run build`) checks the estimator.

## Registration

After a fresh clone or pull, run `npm ci --ignore-scripts` in this directory
to install the locked dependencies. OpenCode loads the built plugin when its
absolute path is registered in `plugins` in
`~/.config/opencode/opencode.json`.
