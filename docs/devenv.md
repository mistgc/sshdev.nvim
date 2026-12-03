# sshdev.nvim Development Environments — Technical Documentation

This document describes **per-workspace development environments** (`DevEnv`):
selecting a Python virtualenv and a Node.js runtime for one remote workspace
without changing `require('sshdev').setup()` or resynchronising the Neovim
profile. Environment variables (`env.txt`) and port forwards are separate
subsystems; see [environment.md](environment.md) and
[port-forwarding.md](port-forwarding.md).

---

## 1. Overview

Environment selection belongs to the **remote workspace**, not to the reusable
Neovim config or nvim profile:

```text
<remote_root>/workspace-profiles/--<host>--<ws-path>--/devenv.json
```

The file stores **intent**, never resolved installation paths. On every
connect sshdev re-reads it and revalidates the environments against the remote
filesystem. A second workspace, or a second client machine, never inherits the
selection:

```json
{
  "version": 1,
  "python": { "mode": "path", "path": ".venv" },
  "node": { "mode": "version", "version": "20.18.1" }
}
```

Missing files and `{}` mean **fully automatic** for every registered language.
An explicit disable is stored as `{ "mode": "off" }`. `auto` is the absence of
a language entry, not a stored mode.

The first release supports:

- **Python**: auto-detect `<workspace>/.venv`, or select a relative, `~/...` or
  absolute remote venv.
- **Node.js**: read `<workspace>/.nvmrc` (then `.node-version`) for an exact
  version, or select an exact version explicitly. Resolution only uses an
  already-installed `nvm`; no manager/runtime is installed.

## 2. Selection precedence

For each language:

1. A persisted explicit `path` / `version`, or `off`.
2. Automatic project detection (`.venv`, `.nvmrc`, `.node-version`).
3. No DevEnv activation for that language.

A malformed persisted entry warns and does **not** silently fall back to
automatic detection for that language. A missing automatic environment is
non-fatal (no activation, a status/log message). An unusable explicitly
selected environment is an error for the command or connection.

## 3. Commands

`:SshDevDevenv` has no `[dest] [workspace]` arguments: run it with an active
session, or use the Lua API for unambiguous offline targeting.

```vim
:SshDevDevenv                         " status for the current workspace
:SshDevDevenv auto                    " re-run detection for the current intent
:SshDevDevenv python                  " Python status / detected candidate
:SshDevDevenv python auto             " clear explicit Python intent; detect .venv
:SshDevDevenv python off              " explicitly disable Python activation
:SshDevDevenv python .venv            " select a workspace-relative venv
:SshDevDevenv python ~/venvs/project  " select an absolute remote venv
:SshDevDevenv node auto               " clear explicit Node intent; read declaration
:SshDevDevenv node off                " explicitly disable Node activation
:SshDevDevenv node 20.18.1            " select an already-installed exact version
```

Paths may contain spaces. Single quotes, tabs, CR/LF, NUL and `..` path
segments are rejected. Completion offers `python`, `node`, `auto`, `off` and
`status`, never local filesystem paths.

Offline targeting uses the Lua API:

```lua
require('sshdev').devenv({
  dest = 'me@host:22',
  workspace = '~/src/app',
  action = 'set',        -- status | refresh | auto | off | set
  language = 'python',   -- python | node
  value = '.venv',
})
```

Typed inside an attached remote UI, `:SshDevDevenv` is forwarded to the client
through the existing control channel when the sshdev plugin file is loaded
there. The client owns persistence, resolution and the runtime push; a remote
server without the command still works, run the command from the client.

## 4. Status output

`:SshDevStatus` gets a one-line summary. The full report is
`:SshDevDevenv`:

```text
workspace: /home/me/src/app
python: auto -> /home/me/src/app/.venv (source: .venv)
  VIRTUAL_ENV=/home/me/src/app/.venv
  PATH prepend: /home/me/src/app/.venv/bin
node: 20.18.1 -> /home/me/.nvm/versions/node/v20.18.1 (manager: nvm)
  PATH prepend: /home/me/.nvm/versions/node/v20.18.1/bin
server: applied at attach; restart existing LSPs/terminals after changes
```

The report also distinguishes `off`, `not detected`, invalid persisted intent,
an unavailable control channel, and a push that was deferred until the next
attach. It never prints arbitrary project files or environment secrets.

## 5. PATH and runtime composition

The remote script prologue is composed in this order:

```text
NetProxy.script_prefix
Env.script_prefix             -- env.txt (the user's base environment)
Scripts.path_augment          -- remote_path_prepend
DevEnv.script_prefix          -- selected runtime, highest priority
```

Within DevEnv, Node precedes Python deterministically. Each selected directory
is prepended once; an exact duplicate already present in the base PATH is
removed from the base, so the selected runtime is both highest-priority and
not duplicated.

The same values reach:

- every remote script (bootstrap, install, server start, control scripts);
- a freshly started remote nvim server, before user config loads;
- a running server through a static Lua chunk over the RPC control channel.

The local ssh/scp process environment is **not** given DevEnv values.

## 6. Runtime transitions

The runtime push is a full-snapshot transition, never a partial update:

1. The server remembers the previous DevEnv snapshot per workspace profile in
   `_G.SSHDEV_DEVENV_APPLIED`.
2. Only PATH entries owned by that previous snapshot are removed (one exact
   occurrence each); unrelated entries and their order are preserved.
3. Only DevEnv-owned environment variables are removed, then the new snapshot's
   `unset` and `env` keys are applied.
4. The new PATH entries are prepended and the new snapshot is stored.

On first attach to a server started before this feature, the start script's
`SSHDEV_DEVENV_MANIFEST` (non-secret names and PATH entries only) tells the
client what to remove. Without prior ownership information sshdev prepends the
new snapshot but never guesses which pre-existing variables or PATH entries
were user-owned; a complete removal then needs `:SshDevConnect!`.

Repeating the same selection is idempotent: PATH does not grow and no duplicate
exports appear.

## 7. Transaction and failure behavior

An explicit selection:

```text
resolve the candidate intent first
  -> on failure: report, keep the old devenv.json and active snapshot
persist devenv.json atomically (temp upload + 0600 + rename)
  -> on failure: keep the old file and active snapshot
replace the active snapshot
push the full snapshot to an attached server
  -> on push failure: keep the persisted intent and report it as deferred
```

The next attach/reconnect replays the snapshot. A late probe from an older
generation cannot replace a newly selected workspace snapshot.

Automatic detection is non-fatal. A broken auto `.venv` or malformed Node
declaration warns and activates nothing; it does not abort the connection.
An explicit bad path/version is a command/connect error, not a silent fallback.

## 8. Python adapter

Automatic mode inspects only `<workspace>/.venv` and requires:

- a directory,
- `pyvenv.cfg`,
- an executable `bin/python`.

It never creates a venv, installs packages, sources activation scripts or sets
`PYTHONPATH`/`python3_host_prog`. The resolved delta is:

```text
VIRTUAL_ENV=<venv>
unset PYTHONHOME
PATH prepend <venv>/bin
```

Explicit paths are resolved against the remote workspace (`.venv`,
`tools/py venv`), the remote `$HOME` (`~/venvs/app`) or as an absolute remote
path. The interpreter `--version` is read only for display, bounded by the
normal SSH timeout, and never executed as code.

## 9. Node adapter (nvm)

Automatic mode reads only `<workspace>/.nvmrc`, then `.node-version`.
Exactly one non-comment, non-empty exact `X.Y.Z` line is accepted; a leading
`v` and surrounding whitespace are trimmed. Aliases (`lts/*`, `node`,
`stable`), semver ranges, `package.json#engines` and extra tokens are out of
scope.

Resolution discovers an existing nvm installation through `$NVM_DIR`, then
`$HOME/.nvm`, and requires `versions/node/v<version>/bin/node` to be
executable. It does not source `nvm`, download Node or install a manager. The
selected installation's `bin` directory is the only PATH addition.

`fnm`, `mise` and other managers can be added later behind the same adapter
interface; there is no persisted manager selector in the first release.

## 10. Startup and reconnect

On connect/install/sync:

```text
start net proxy forward
Env.load()                    -- env.txt
DevEnv.load()                 -- fetch/validate devenv.json
DevEnv.resolve()              -- clean probes, one active snapshot
Bootstrap.ensure/prepare/...  -- sees the selected environment
attach
NetProxy.push -> Env.push -> remote PATH push -> DevEnv.push
```

The initial probe and DevEnv's own probes use a **clean runner**
(`Ssh.run_script_clean`): it keeps authentication, timeouts, the net proxy and
`env.txt`, but omits DevEnv injection, so an old venv/Node bin cannot create a
false positive.

The existing control-channel keeper already replays the attach-time pushes on
reconnect; DevEnv needs no separate reconnect mechanism.

## 11. Existing processes

No LSP, terminal or Neovim server is restarted automatically. A successful
runtime change affects children spawned afterwards:

- open a new terminal/job to use the new runtime;
- restart an existing LSP client to pick it up;
- config-time `vim.env` effects require a server restart
  (`:SshDevConnect!`).

## 12. Security and non-goals

DevEnv never:

- creates a venv, installs Python/Node or a manager, or downloads a runtime;
- sources `.envrc`, `activate`, shell rc files or project activation scripts;
- discovers parent/nested/monorepo environments;
- sets `python3_host_prog`, LSP `pythonPath`/`venvPath` or global `vim.env` on
  `BufEnter`;
- writes to the project directory or prints file contents/secrets.

The ownership manifest contains only variable names and PATH entries. Values
travel as MessagePack arguments to the static runtime chunk, never as Lua
source, and are shell-quoted in the script prologue. `devenv.json` is mode
0600 for consistency with other workspace-private state.

## 13. Troubleshooting

- **`python: auto -> not detected`** — the remote workspace has no usable
  `.venv` (directory + `pyvenv.cfg` + executable `bin/python`). Create it on
  the remote host; sshdev does not create it.
- **`python: off`** — `devenv.json` contains `{ "mode": "off" }`. Run
  `:SshDevDevenv python auto`.
- **`node: auto -> not detected`** — no declaration, no nvm, or the declared
  version is not installed. Install the exact version with nvm on the remote.
- **`invalid persisted intent`** — fix or remove the bad language entry in
  `devenv.json`; an invalid explicit choice never becomes automatic.
- **Selection saved but not active** — the running server was unreachable;
  reconnect with `:SshDevAttach` (or restart with `:SshDevConnect!`).
- **Old PATH entry still present** — the server predates the DevEnv manifest;
  `:SshDevConnect!` restarts it with a clean environment.
- **New terminal still uses the old runtime** — the change affects children
  started after the push; existing LSPs/terminals keep their environment.
- **Command not available in the attached UI** — the sshdev plugin file is not
  loaded on the remote; run `:SshDevDevenv` from the client.

## 14. Source index

| Module | Responsibility |
| --- | --- |
| `lua/sshdev/devenv/init.lua` | registry, intent dispatch, load/resolve, select transaction, status, runtime push |
| `lua/sshdev/devenv/store.lua` | `devenv.json` parse/validate/fetch/atomic persist |
| `lua/sshdev/devenv/snapshot.lua` | delta merge, deterministic PATH order, shell/runtime rendering, ownership manifest |
| `lua/sshdev/devenv/remote.lua` | clean runner and structured probe errors |
| `lua/sshdev/devenv/python/init.lua` | `.venv` detection and explicit venv paths |
| `lua/sshdev/devenv/node/init.lua` | declaration selection and resolution orchestration |
| `lua/sshdev/devenv/node/detect.lua` | strict `.nvmrc` / `.node-version` parsing |
| `lua/sshdev/devenv/node/nvm.lua` | nvm discovery and exact installed-version resolution |
| `lua/sshdev/ssh.lua` | clean prologue + DevEnv prologue composition, runtime execution |
| `lua/sshdev/session.lua` | startup load/resolve, attach/reconnect push, `:SshDevDevenv` client flow |
| `lua/sshdev/remote_scripts.lua` | `devenv_fetch`, `devenv_prepare`, `devenv_store`, Python/Node probes, start manifest |
| `lua/sshdev/layout.lua` | `<workspace-profile>/devenv.json` path |
