# Troubleshooting the sshdev VHS demo

## Stale remote server state

**Symptom:** `:SshDevConnect` reports “the remote server is running but its
listen address is unknown”, or the prewarm loop never sees `REMOTE`.

The workspace profile has stale `server.pid` / `server.addr` files, or an old
headless server is still alive. Recover inside the sandbox container:

```bash
docker exec -u tester sshdev-vhs-test sh -c '
  for p in $(ps -eo pid,args | grep "nvim --headless" | grep -v grep | awk "{print \$1}"); do
    kill "$p"
  done
'
```

Then remove the known state files from the workspace profile and prewarm again:

```bash
docker exec -u tester sshdev-vhs-test sh -c '
  for ws in ~/.sshdev.nvim/workspace-profiles/*home-tester-proj-demo--; do
    [ -d "$ws" ] || continue
    rm -f "$ws"/session.vim "$ws"/server.pid "$ws"/server.addr "$ws"/server.log
  done
'
```

`scripts/record-demo.sh` performs both steps before every recording.

## First attach shows the Neovim intro screen

The remote server was started without a file open. Prewarm must connect, run
`:e src/app.py`, and then `:detach`. `record-demo.sh` does this by default. If
the tape uses another file, pass `--prewarm-file <path>`.

## `Wait+Screen` times out

- VHS defaults to a 15-second wait. The tape template sets
  `Set WaitTimeout 45s`; keep it.
- A first-time sandbox must download Neovim and install the profile. Allow up
  to 600 seconds for prewarm (`--prewarm-timeout`). On a slow network, seed the
  release from an existing container with `setup-sandbox.sh --nvim-from <name>`.
- If the prewarm pane is stuck on “opening the reconnect proxy” or a stale
  state error, run the stale-state recovery above and retry.

## `:SshDevStatus` never appears

Typed inside the attached session, `:SshDevStatus` is forwarded to the client.
The transient “was forwarded to the client” notice can leave a `Press ENTER`
prompt that blocks the actual status result behind it. If status output is
required, press `Enter` once to dismiss the notice, then wait for
`local nvim:`. Prefer omitting status from short demo GIFs.

## VHS reports `Expected file path after output`

VHS 0.12 does not accept an absolute path in the `Output` line. Use a bare
filename and run VHS from the GIF's directory:

```bash
cd /path/to/output-dir
vhs /path/to/demo.tape
```

`scripts/record-demo.sh` handles this automatically.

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

## Docker/SSH setup failures

- If the container exists but SSH is rejected, the image may have been built
  with an older public key. `scripts/setup-sandbox.sh` detects this and recreates
  its own container.
- If the port is busy, pass `--port <free-port>` to both `setup-sandbox.sh` and
  `record-demo.sh`.
- Check container logs with `docker logs <container>` when SSH never comes up.
- The sandbox needs outbound network access to download the remote Neovim
  release on first use.

## Cleanup

Stop the remote server and remove its transient pid/address files:

```bash
docker exec -u tester sshdev-vhs-test sh -c '
  for p in $(ps -eo pid,args | grep "nvim --headless" | grep -v grep | awk "{print \$1}"); do
    kill "$p"
  done
  for ws in ~/.sshdev.nvim/workspace-profiles/*home-tester-proj-demo--; do
    [ -d "$ws" ] || continue
    rm -f "$ws"/server.pid "$ws"/server.addr
  done
'
```

Do not delete the demo root or the sandbox container unless you intentionally
want the next run to rebuild them.
