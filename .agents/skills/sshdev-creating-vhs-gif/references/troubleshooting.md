# Troubleshooting the sshdev VHS demo

Sandbox startup, Docker/SSH failures, and stale remote server state are covered
in `../../sshdev-setting-up-sandbox/references/troubleshooting.md`.

## First attach shows the Neovim intro screen

The remote server was started without a file open. Prewarm must connect, run
`:e src/app.py`, and then `:detach`. The record scripts do this by default. If
the tape uses another file, pass `--prewarm-file <path>`.

## `Wait+Screen` times out

- VHS defaults to a 15-second wait. The tape template sets
  `Set WaitTimeout 45s`; keep it.
- A first-time sandbox must download Neovim and install the profile. Allow up
  to 600 seconds for prewarm (`--prewarm-timeout`). On a slow network, seed the
  release from an existing container with the
  `sshdev-setting-up-sandbox` skill's `--nvim-from <name>`.
- If the prewarm pane is stuck on “opening the reconnect proxy” or a stale
  state error, run the stale-state recovery above and retry.

## `:SshDevStatus` never appears

Typed inside the attached session, `:SshDevStatus` is forwarded to the client.
The transient “was forwarded to the client” notice can leave a `Press ENTER`
prompt that blocks the actual status result behind it. If status output is
required, press `Enter` once to dismiss the notice, then wait for
`local nvim:`. Prefer omitting status from short demo GIFs.

## net_proxy demo cannot resolve the destination

`record-net-proxy.sh` prepares the demo HOME with an SSH `Host <dest>` alias
plus `~/bin/ssh` and `~/bin/scp` wrappers. OpenSSH resolves `~` from the
account's passwd entry, not from the demo `$HOME`, so running the tape without
those wrappers fails with `Could not resolve hostname`. Run the record script,
or create the same alias and wrappers by hand.

## The remote `$HTTP_PROXY` is not the configured 7890

This is expected for a loopback `net_proxy`: sshdev carries the client-side
proxy to the remote over `ssh -R`, so the remote sees
`http://127.0.0.1:<tunnel-port>`. `record-net-proxy.sh` puts that explanation
in the final floating note. If the note is missing, the tape does not call
`SshdevDemoProxyNote()`.

## VHS reports `Expected file path after output`

VHS 0.12 does not accept an absolute path in the `Output` line. Use a bare
filename and run VHS from the GIF's directory:

```bash
cd /path/to/output-dir
vhs /path/to/demo.tape
```

`scripts/record-demo.sh` and `scripts/record-net-proxy.sh` handle this
automatically.

## The GIF starts with a half-typed command

The visible recording began while the first command was already being typed.
Keep `Sleep 500ms` after `Show` and before the first `Type`. Re-record after
changing that timing.

## Swap-file warning in the first frame

The demo config must contain:

```lua
vim.opt.swapfile = false
vim.opt.shortmess:append('A')
```

Also remove stale local swap files if an earlier VHS run was killed.

## Sandbox and cleanup failures

See `../../sshdev-setting-up-sandbox/references/troubleshooting.md` for Docker
or SSH startup failures, key/image rebuilds, port conflicts, stale remote
server state, and cleanup commands. `record-demo.sh` resets the recording
workspace before every run; `record-net-proxy.sh` resets it too and also
rewrites the demo HOME for the net_proxy scenario.
