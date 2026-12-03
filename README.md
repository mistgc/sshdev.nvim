# sshdev.nvim

Remote development for Neovim that works like **VS Code Remote - SSH**: your
**local Neovim UI** attaches over an SSH tunnel to a remote `nvim --headless
--listen` server. `sshdev.nvim` automatically bootstraps a matching remote
Neovim binary, syncs **your local Neovim config** and plugins into a reusable
remote profile, and maintains persistent per-workspace sessions with session
restore, auto-reconnect, and port/proxy forwarding.

## Demo

| Connect, edit, and restore a remote session | `net_proxy` tunnelled over `ssh -R` |
| :---: | :---: |
| <img src="assets/demo.gif" alt="sshdev.nvim demo: connect to a remote workspace, edit a file, quit, reconnect and restore the session" width="420"> | <img src="assets/net-proxy.gif" alt="sshdev.nvim net_proxy demo: a client-side proxy is tunnelled to the remote over ssh -R" width="420"> |

The second demo configures `net_proxy`: the client-side proxy
(`127.0.0.1:7890`) is carried to the remote over `ssh -R`, so the remote sees a
loopback tunnel port instead of `7890`.

## How it works

<img src="assets/how-it-works.svg" alt="How sshdev.nvim works" width="840">

```text
local UI / --remote-ui client  ⇄  ssh -N -L  ⇄  remote nvim --headless --listen
```

- **nvim profile** — your uploaded config, plugin instances and a link to one
  nvim release. It is keyed by the local hostname, nvim version and config
  content hash, so every workspace with the same config reuses the same
  installed plugins.
- **workspace profile** — the session and server state for one
  `(client machine, project directory)` pair. It links to an nvim profile.
- **UI proxy** — with `reconnect = true` (the default), a local relay owns the
  SSH tunnel and re-attaches the same UI after a network drop.

## Requirements

- **Local**: Neovim ≥ 0.12 (`:connect`), `ssh` and `scp` (OpenSSH ≥ 7.6).
- **Remote**: Linux or macOS with `sh`, `tar`, `curl`, and sshd allowing TCP
  forwarding.
- Key-based authentication is recommended. Password-only hosts work with
  `auth = 'auto'` using an OpenSSH client ≥ 8.4; 2FA / keyboard-interactive
  prompts need key auth.
- Verify both sides with `:checkhealth sshdev`.

## Installation

With `lazy.nvim`:

```lua
{
  'mistgc/sshdev.nvim',
  cmd = {
    'SshDevConnect', 'SshDevAttach', 'SshDevInstall', 'SshDevSync',
    'SshDevStop', 'SshDevStatus', 'SshDevForward', 'SshDevEnv', 'SshDevDevenv',
    'SshDevHistory', 'SshDevProfiles', 'SshDevLog',
  },
  config = function()
    require('sshdev').setup({
      host = 'me@myhost',       -- default destination
      workspace = '~/src/app',  -- default remote project directory
    })
  end,
}
```

For the optional fuzzy pickers, add `nvim-telescope/telescope.nvim` as a
dependency; `setup()` loads the extension automatically when it is present.

## Usage

```vim
:SshDevConnect                          " picker: remembered connections + new
:SshDevConnect me@myhost                " any [user@]host[:port]
:SshDevConnect me@myhost:2222 ~/src/app " explicit destination and workspace
:SshDevConnect work                     " a name from setup({ remotes = ... })
:SshDevConnect me@myhost ~/src/app --auth=password
:SshDevConnect me@myhost ~/src/app --nvim-profile=--laptop--v0.12.6--1a2b3c4d--
:SshDevConnect!                         " restart the server and resync the profile
```

- `:q` behaves normally: the remote server quits and writes `session.vim`.
  The next `:SshDevConnect` restores buffers, windows and layout.
- A missing nvim profile is installed once (config upload + headless plugin
  install); later workspaces with the same config reuse it.
- `reconnect = true` keeps the local UI alive across Wi-Fi, VPN or SSH drops.
  Only the link is rebuilt; the remote server and session keep running.
- Port forwards and environment variables are edited per workspace:

```vim
:SshDevForward   " edit forward.txt; a line like 3000 = 127.0.0.1:3000
:SshDevEnv       " edit env.txt; a line like DATABASE_URL=postgres://127.0.0.1:5432/app
:SshDevDevenv    " select this workspace's Python venv / Node runtime
```

`:SshDevForward` and `:SshDevEnv` also accept `[dest] [workspace]` and work
without an active session. `:SshDevDevenv` uses the active workspace; offline
targeting goes through `require('sshdev').devenv({ dest = ..., workspace = ... })`.
Details: `:h sshdev-forwards`, `:h sshdev-env`, `:h sshdev-devenv`.

## Commands

| Command | Arguments | Purpose |
| --- | --- | --- |
| `:SshDevConnect[!]` | `[dest] [workspace] [--nvim-profile=<key>] [--auth=<auto/password/key>]` | Bootstrap and attach. Without arguments, open the picker. `!` restarts the server and resyncs. |
| `:SshDevAttach` | `[dest] [workspace]` | Attach to a running server without bootstrapping. |
| `:SshDevInstall` | `[dest] [workspace] [--nvim-profile=<key>]` | Install the nvim binary, config, plugins and workspace profile. Do not start a server. |
| `:SshDevSync` | `[dest] [workspace]` | Re-upload the config and reinstall plugins into the nvim profile. |
| `:SshDevStop` | | Stop the remote server (saving `session.vim`) and the local tunnel. |
| `:SshDevStatus` | | Report the session, profiles, tunnel and remote server state. |
| `:SshDevHistory` | `[dest]` | Pick a remembered workspace for this client host and reconnect. |
| `:SshDevProfiles` | `[dest]` | List reusable nvim profiles on the remote. |
| `:SshDevForward` | `[dest] [workspace]` | Edit `forward.txt`; save to apply the port forwards. |
| `:SshDevEnv` | `[dest] [workspace]` | Edit `env.txt`; save to inject the environment variables. |
| `:SshDevDevenv` | `[python\|node] [auto\|off\|status\|<value>]` | Select the workspace's Python venv / Node runtime (persisted in `devenv.json`). |
| `:SshDevLog` | | Open the sshdev log. |
| `:checkhealth sshdev` | | Verify the local and remote environment. |
| `:Telescope sshdev connections` | | Open the connection picker with Telescope. |

Inside an attached session, `:SshDevStop`, `:SshDevStatus`, `:SshDevSync`,
`:SshDevInstall`, `:SshDevProfiles` and `:SshDevDevenv` are forwarded to the
client over the RPC control channel. `:SshDevConnect`, `:SshDevAttach` and
`:SshDevHistory` still belong to the local UI; `:detach` first. See
`:h sshdev-attached-commands`.

## Configuration

There is no separate config file: configuration is the `setup()` call. Every
option is optional; `host`, `workspace` and `net_proxy` are unset by default.

Minimal configuration:

```lua
require('sshdev').setup({
  host = 'me@myhost',
  workspace = '~/src/app',
})
```

All options and their defaults:

```lua
require('sshdev').setup({
  host = nil,                     -- e.g. 'me@myhost'
  remotes = {},                   -- name -> '[user@]host[:port]'
  workspace = nil,                -- remote project dir; defaults to remote $HOME
  workspace_profile = nil,        -- force the workspace profile dir name
  nvim_profile = 'auto',          -- 'auto' | '--<host>--<version>--<hash8>--'

  session = true,                 -- save session.vim when the server exits
  restore_session = true,         -- restore session.vim on the next start
  forward_on_connect = true,      -- re-apply forward.txt on connect/attach
  env_on_connect = true,          -- re-inject env.txt on connect/attach

  ssh_bin = 'ssh',
  scp_bin = 'scp',
  ssh_args = {},                  -- e.g. { '-i', '~/.ssh/id_ed25519' }
  auth = 'auto',                  -- 'auto' | 'password' | 'key'

  remote_root = '~/.sshdev.nvim',
  nvim_version = 'auto',          -- 'auto' | 'v0.12.6' | 'nightly' | 'stable'

  net_proxy = nil,                -- e.g. 'http://127.0.0.1:7890'
  net_proxy_forward = 'auto',     -- 'auto' | true | false
  net_proxy_remote_port = 'auto', -- 'auto' | 1-65535
  net_proxy_env = true,
  net_proxy_no_proxy = 'localhost,127.0.0.1,::1',
  download_mirror = 'https://github.com/neovim/neovim/releases/download',

  headless_commands = {},         -- e.g. { 'Lazy! sync' }
  excludes = { '.git', '.github' },
  remote_path_prepend = { '~/.cargo/bin', '~/.local/bin', '~/bin' },

  attach = 'auto',                -- 'auto' | 'connect' | 'terminal' | 'command'
  reconnect = true,               -- keep the UI alive across network drops
  history = true,
  history_limit = 50,
  timeouts = { ssh = 60, download = 600, install = 900, attach = 30, lock = 120 },
})
```

`headless_commands` is empty by default; plugin managers need their own command
(`Lazy! sync`, `PackerSync`, ...). Full descriptions: `:h sshdev-setup`.

## Terminology

| Term | Meaning |
| --- | --- |
| **workspace** | The remote project directory the server runs in, e.g. `~/src/app`. |
| **nvim profile** | Reusable `--<local-hostname>--<nvim-version>--<hash8-config-content>--` bundle: uploaded config, plugin data and nvim binary link. Keyed by config content, so plugins are installed once per config. |
| **workspace profile** | Per-`(client machine, workspace)` state: `session.vim`, `forward.txt`, `env.txt`, `devenv.json`, server pid/address/log and a link to the nvim profile. |
| **forward.txt / env.txt** | Per-workspace declarations edited with `:SshDevForward` / `:SshDevEnv`. |
| **devenv.json** | Per-workspace Python/Node intent selected with `:SshDevDevenv`; resolved fresh on every connect. |
| **net proxy** | Outbound HTTP/SOCKS proxy used by the remote side (`net_proxy`); a loopback proxy on your machine is tunnelled to the server. |
| **UI proxy** | Local msgpack-RPC relay that survives SSH drops (`reconnect`). Not a network proxy. |

## Remote directory layout

All of this lives on the **remote** host, under `remote_root`
(default `~/.sshdev.nvim`):

```text
~/.sshdev.nvim/
├── nvim-bins/
│   └── <nvim-version>/                    shared nvim release
│       ├── bin/nvim
│       └── .platform                      OS/arch marker
├── nvim-profiles/
│   └── --<local-hostname>--<nvim-version>--<hash8>--/
│       ├── nvim-bin -> ../../nvim-bins/<nvim-version>/
│       ├── nvim-config/                   uploaded stdpath('config')
│       ├── xdg/share/                     plugins (XDG_DATA_HOME)
│       ├── xdg/state/  xdg/cache/         state and cache
│       ├── nvim-version  config-hash  client-host
│       ├── .ready                         install-complete marker
│       ├── .install.log                   headless install log
│       └── .staging-<token>/  .bootstrap.lock/   transient bootstrap state
└── workspace-profiles/
    └── --<local-hostname>--<workspace-path>--/
        ├── nvim-profile -> ../../nvim-profiles/<key>/
        ├── nvim-profile.txt  workspace.txt  client-host
        ├── session.lua                    server-side session helper
        ├── session.vim  forward.txt  env.txt  devenv.json  last_used
        └── server.pid  server.addr  server.log
```

- The server runs with `NVIM_APPNAME=nvim-config` and the `XDG_*_HOME`
  variables pointing into the nvim profile, so plugins land in
  `<nvim-profile>/xdg/share/nvim-config/`.
- A profile is reused when `.ready` matches the current config content hash.
  Editing config creates a new profile; `touch`ing files does not.
- Stop the server before deleting an nvim profile, and only delete profiles no
  workspace profile links to.
- Local state lives outside the remote root: history in
  `stdpath('data')/sshdev/history.json`, askpass/forward/env mirrors and
  UI-proxy logs in `stdpath('cache')/sshdev/`.
- Old layout / `install_commands` rename: see `:h sshdev-layout`.

## Documentation

| Document | Contents |
| --- | --- |
| [`doc/sshdev.txt`](doc/sshdev.txt) (`:help sshdev`) | Complete commands, options, workflows and troubleshooting. |
| [`docs/remote-connection.md`](docs/remote-connection.md) | Connection pipeline, profiles, auth, attach and net proxy. |
| [`docs/ui-proxy.md`](docs/ui-proxy.md) | Why reconnect needs a local relay, plus its RPC routing, state machine and limits. |
| [`docs/port-forwarding.md`](docs/port-forwarding.md) | `forward.txt` format, lifecycle, rollback and troubleshooting. |
| [`docs/environment.md`](docs/environment.md) | `env.txt` format, runtime injection and security notes. |
| [`docs/devenv.md`](docs/devenv.md) | Per-workspace Python/Node runtime selection, persistence, PATH composition and limits. |
| `:checkhealth sshdev` | Verify local and remote prerequisites. |

## License

MIT — see [LICENSE](LICENSE).
