---
name: sshdev-creating-vhs-gif
description: "Create a VHS tape and record a terminal demo GIF for sshdev.nvim against a local Docker SSH sandbox. Use when asked to produce or refresh an sshdev demo GIF; the caller supplies the tape path and GIF output path."
---

# sshdev-creating-vhs-gif

Create the VHS tape and record the GIF for an sshdev.nvim terminal demo. The
tape path and GIF output path are caller inputs: resolve them from the request
or repo context. Do not hardcode `assets/demo.tape` or `assets/demo.gif`.

Sandbox startup and cleanup are owned by the sibling
`sshdev-setting-up-sandbox` skill. Reuse it instead of duplicating Docker or
SSH setup here.

## Inputs

Required:

- `tape_path` — where to write the `.tape`
- `output_path` — where VHS writes the `.gif`

Optional: repo root, demo root, destination name, workspace, target file, and
the demo scenario. If a required path is missing or ambiguous, ask. If the tape
already exists, read it first and confirm before replacing it; `create-tape.sh`
refuses to overwrite unless `--force` is passed.

Do not modify repo-tracked files or run git commit. The scripts may overwrite
the requested GIF.

## Workflow

Run these commands from this skill directory. Pass the sshdev.nvim checkout
explicitly; do not assume the current directory is that checkout.

1. Prepare the sandbox (idempotent):

   ```bash
   bash ../sshdev-setting-up-sandbox/scripts/setup-sandbox.sh --repo /path/to/sshdev.nvim
   ```

   Read `../sshdev-setting-up-sandbox/SKILL.md` for the sandbox interface and
   cleanup commands.

   Re-run it after changing plugin code so the demo HOME gets the new plugin
   copy. The config hash changes, so the first prewarm installs a new remote
   profile.

   On a slow network, seed the remote Neovim release from an existing sandbox
   instead of downloading it again:

   ```bash
   bash ../sshdev-setting-up-sandbox/scripts/setup-sandbox.sh \
     --repo /path/to/sshdev.nvim --nvim-from sshdev-sandbox
   ```

2. Create the standard demo tape:

   ```bash
   bash scripts/create-tape.sh --tape /path/to/demo.tape --output /path/to/demo.gif
   ```

   The script renders `assets/default.tape.tmpl` and writes the GIF basename
   into the tape's `Output` line. For a different scenario, edit the generated
   tape after creation while preserving the recording settings and invariants
   below.

3. Record and validate:

   ```bash
   bash scripts/record-demo.sh --tape /path/to/demo.tape --output /path/to/demo.gif
   ```

   The script stops stale remote servers, removes stale session/pid/address
   state, resets the demo file, prewarms a remote server with the target file
   open, runs VHS, and writes verification frames under the demo root's
   `verify/` directory.

   For the `net_proxy` scenario, use `scripts/record-net-proxy.sh` instead; it
   prepares the demo HOME as well (see “Net proxy demo” below).

4. Inspect `verify/first.png`, `verify/last.png`, and `verify/montage.png`.
   The first frame must be a clean shell prompt (not a half-typed command).
   The last frame must show `REMOTE <workspace>` and the edited marker
   (`edited through sshdev.nvim` for the default scenario).

## Recording invariants

- Use `Set WaitTimeout 45s` and `Wait+Screen` for attach/restore points. The
  VHS default timeout is only 15 seconds.
- Do not put `:SshDevStatus` in the demo tape. Its forwarded notice can block
  the actual status behind a `Press ENTER` prompt and make `Wait+Screen` time
  out. See `references/troubleshooting.md` for the workaround when status output
  is explicitly required.
- Always stop the remote Neovim server before deleting `server.pid`,
  `server.addr`, or `session.vim`. Stale files produce
  “the remote server is running but its listen address is unknown”.
- Prewarm with `:e <prewarm-file>` followed by `:detach`. This leaves the
  server running with the file open and does not create `session.vim`. Without
  it, the first attach shows the Neovim intro screen.
- VHS `Output` must be a bare filename. `record-demo.sh` and
  `record-net-proxy.sh` change to the GIF directory before running VHS, so
  `Output demo.gif` lands in the requested directory. Do not put an absolute
  path in `Output`.
- `TypingSpeed` is scaled by `PlaybackSpeed`: `150ms` at `2.0x` plays back as
  roughly `75ms` per character.
- Keep `swapfile=false` in the demo config to avoid W325 swap-file warnings.
- Use `:q` to end the remote session (it saves `session.vim`) and reconnect to
  prove the restore. Use `:detach` only for the prewarm step.
- In the `net_proxy` demo, the remote `$HTTP_PROXY` is intentionally a tunnel
  port, not the client-side proxy port (`7890` by default). Keep the final
  note that explains the `ssh -R` forward.

## Custom scenarios

Start from the generated tape. Keep the settings block and the invariants above;
change the `Type`/`Wait+Screen` sequence to match the requested workflow. Use
`record-demo.sh --prewarm-file <relative-path>` when the tape opens a different
file, or `--skip-prewarm` when the scenario manages its own server state.

The `sshdev-setting-up-sandbox` skill provides the scenario-neutral sandbox.
For another feature demo, add a `scripts/record-<feature>.sh` with the same
core options (`--tape`, `--output`, `--demo-root`, `--container`, `--port`),
reset/prewarm that feature's state, run VHS, and validate the result. Keep
`create-tape.sh` and `assets/default.tape.tmpl` focused on the standard
connect/edit/restore demo. Record scripts share and reset the sandbox
container; run them sequentially, or give parallel runs their own
`--container`, `--port`, and `--demo-root`.

### Net proxy demo

`scripts/record-net-proxy.sh` implements the `net_proxy` scenario:

```bash
bash scripts/record-net-proxy.sh \
  --tape /path/to/net-proxy.tape --output /path/to/net-proxy.gif
```

Create the tape from the standard template, then replace the edit/restore
sequence with: `nvim`, the buffer `setup()` call, `:%lua`,
`:SshDevConnect <dest> <workspace>`, `:term echo $HTTP_PROXY`, and
`SshdevDemoProxyNote()`.

Before prewarming, the script rewrites the demo HOME's `init.lua`,
`~/.ssh/config`, and `ssh`/`scp` wrappers. This lets the tape call
`require('sshdev').setup({ net_proxy = ... })` from a buffer with `:%lua` and
still run `:SshDevConnect <dest>` without `host`/`remotes` in that setup call.
The wrappers are needed because OpenSSH resolves `~` from the account's passwd
entry, not the demo `$HOME`.

`--proxy URL` supplies the client-side proxy shown in the final note. When it
is omitted, the script reads `net_proxy = '...'` from the tape (falling back to
`http://127.0.0.1:7890`). A tape that does not call
`SshdevDemoProxyNote()` still records, but the final frame will not explain why
the remote address is not the client proxy port.

This script replaces the sandbox's standard `init.lua`. Re-run
`setup-sandbox.sh` before recording the standard `record-demo.sh` scenario if
you need the generated config back.

## References

- `../sshdev-setting-up-sandbox/SKILL.md` — sandbox startup, defaults, and
  cleanup.
- `../sshdev-setting-up-sandbox/references/troubleshooting.md` — Docker/SSH
  startup and sandbox recovery.
- `references/troubleshooting.md` — VHS-specific stale state, wait timeouts,
  path parsing, and frame validation.
