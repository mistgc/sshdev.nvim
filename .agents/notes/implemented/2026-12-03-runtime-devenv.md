---
schema: project-notes/v2
type: implemented
date: 2026-12-03
topic: runtime-devenv
title: Per-workspace runtime development environments
module: lua/sshdev/devenv
tags: [devenv, python, node, nvm, workspace, ssh]
sources:
  spec: .agents/local/plans/2026-12-03-runtime-devenv-plan.md
commits:
  - 320536c feat(devenv): add per-workspace runtime environments
---

# Per-workspace runtime development environments — Implemented

## Outcome

sshdev.nvim now resolves a Python venv and a Node runtime per remote
workspace, persists only the user's intent, and applies the resolved snapshot
to the server environment and every remote script. The feature is live in
`lua/sshdev/devenv/` and wired into connect/install/sync/attach, so this note
is classified `implemented`.

## Context

Before this change, runtimes had to come from the reusable Neovim profile or
the workspace `env.txt`. That made per-project venvs and `.nvmrc` versions
awkward and could leak one workspace's environment into another. The agreed
design keeps language selection out of `setup()`, stores intent in the
workspace profile, and never installs runtimes or executes project activation
scripts.

## Source documents

| Document | Where it lives | Role in this work |
|---|---|---|
| PRD | none | none |
| Quality contract | none | none |
| SPEC | `.agents/local/plans/2026-12-03-runtime-devenv-plan.md` | agreed data model, precedence, execution order, adapter behavior, and acceptance matrix |

## What actually happened

- `lua/sshdev/devenv/init.lua` owns the adapter registry, intent loading,
  resolution, selection transactions, status, and runtime push. Public entry
  points are `M.prepare`, `M.resolve`, `M.select`, `M.devenv` (via
  `lua/sshdev/session.lua`), and `M.status_lines`.
- `store.lua` validates `devenv.json` (schema version 1), fetches it with a
  clean runner, and installs it atomically: upload `devenv.json.tmp-<token>`,
  `chmod 600`, rename.
- `snapshot.lua` merges adapter deltas in fixed order, composes PATH with Node
  before Python, renders the shell prologue, and carries the self-contained
  `RUNTIME_CHUNK` used on a running server.
- `python/init.lua` auto-detects `<workspace>/.venv`; explicit values accept
  workspace-relative, `~/...`, and absolute paths. A venv requires
  `pyvenv.cfg` and an executable `bin/python`.
- `node/{init,detect,nvm}.lua` read `.nvmrc` then `.node-version`, accept only
  exact `X.Y.Z`, and resolve an already-installed nvm version under
  `$NVM_DIR` or `$HOME/.nvm`.
- `session.lua` now runs `DevEnv.clear/load/prepare` in connect/install/sync,
  pushes the full snapshot last in `prepare_attached_session`, and implements
  `:SshDevDevenv` with client-side ownership. `SshDevDevenv` is in the
  client-command whitelist.
- `ssh.lua` adds `run_script_clean()` for DevEnv probes and appends
  `DevEnv.script_prefix()` to `script_prologue()`. `bootstrap.lua` exports
  `SSHDEV_DEVENV_MANIFEST` in the server start script so the first push to an
  already-running server can remove exactly what that start exported.
- `:SshDevDevenv` supports status, global refresh, per-language `auto`/`off`,
  and explicit values. The Lua API is `require('sshdev').devenv(opts)`.

## Worth remembering

- `:SshDevDevenv auto` re-runs detection but is deliberately not a mutation:
  it must not create or rewrite `devenv.json`.
- A failed explicit selection resolves before persisting, so the intent file
  and active snapshot stay unchanged. Automatic misses stay non-fatal.
- Selection operations are serialized in a coroutine and claim a generation
  at start; an older refresh finishing late is discarded instead of
  invalidating a newer selection.
- Runtime transitions remove only entries owned by the previous snapshot.
  First push to a pre-feature server falls back to the non-secret start-script
  manifest and never guesses at user-owned PATH entries or variables.
- Selected runtimes affect new children only. Existing LSPs/terminals need a
  user restart; config-time effects need `:SshDevConnect!`.
- Non-goals remain: no runtime installation, no Conda/Poetry/uv/fnm/mise,
  no parent-directory discovery, no `.envrc`, and no rewriting of
  `python3_host_prog` or LSP `pythonPath` settings.

## Verification

`tests/run.lua` passes with 1468 checks, `tests/loadcheck.lua` loads every
module, and the Docker SSH smoke test passes end to end: cold-start injection,
refresh without persistence, Python switch, Node/Python `off`, both `auto`,
invalid-selection atomicity, forced restart replay, `0600` intent mode, and no
DevEnv-created files in the project directory.
