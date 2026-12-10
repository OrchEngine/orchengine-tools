# OpenCode plugins

Plugins and CLIs that run alongside OpenCode, kept in this repo so they share
the same tooling and release process.

- `opencode-usage-review/` — daily AI usage review: quota, active time, rework,
  and outcome labels. See its README for the CLI, the OpenCode plugin path, and
  the systemd timer setup.
- `opencode-antigravity-acp/` — OpenCode V2 provider plugin exposing the Google
  Antigravity CLI (`agy`, provider `google-agy`/`antigravity`) over ACP. See its
  README for requirements and setup.

Each entry is a regular directory in this repo. None of them are git submodules.
- `opencode-quota/` — vendored @slkiser/opencode-quota 6.2.2 with local AGY patches. See its README; not yet registered (live copy stays in ~/.config).
