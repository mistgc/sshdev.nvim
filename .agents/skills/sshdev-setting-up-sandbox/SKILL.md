---
name: sshdev-setting-up-sandbox
description: "Prepare an isolated Docker SSH sandbox and demo HOME for sshdev.nvim manual tests, smoke tests, and VHS demos. Use when asked to start, recreate, or seed a local sshdev test sandbox; not for recording GIFs."
---

# sshdev-setting-up-sandbox

Prepare a reusable, idempotent SSH sandbox for sshdev.nvim. The setup creates a
Docker sshd host, a local demo HOME with this checkout vendored as a plugin, a
key pair, and a remote workspace. Re-run it after changing plugin code so the
demo HOME receives the new copy.

This skill owns sandbox startup only. Recording, prewarming, and GIF validation
belong to `../sshdev-creating-vhs-gif/SKILL.md`.

## Inputs

`--repo` is required unless the current directory is an sshdev.nvim checkout or
`SSHDEV_REPO` is set.

Run from this skill directory:

```bash
bash scripts/setup-sandbox.sh --repo /path/to/sshdev.nvim
```

Options:

- `--demo-root PATH` — sandbox root containing `home/`, keys, and build files
- `--container NAME` — Docker container name
- `--image NAME` — Docker image name
- `--port N` — host loopback port forwarded to the container's sshd
- `--dest NAME` — sshdev destination name written into the demo config
- `--workspace PATH` — remote workspace, either `~/...` or absolute
- `--nvim-from NAME` — copy `~/.sshdev.nvim/nvim-bins` from another running
  sandbox container instead of downloading Neovim on first attach

Defaults come from `SSHDEV_SANDBOX_*` environment variables:

| Setting | Default |
| --- | --- |
| `SSHDEV_SANDBOX_ROOT` | `${XDG_CACHE_HOME:-$HOME/.cache}/sshdev-sandbox` |
| `SSHDEV_SANDBOX_CONTAINER` | `sshdev-sandbox` |
| `SSHDEV_SANDBOX_IMAGE` | `sshdev-sandbox-sshd` |
| `SSHDEV_SANDBOX_PORT` | `2223` |
| `SSHDEV_SANDBOX_DEST` | `sandbox` |
| `SSHDEV_SANDBOX_WORKSPACE` | `~/proj/demo` |
| `SSHDEV_SANDBOX_NVIM_FROM` | unset |

The older `SSHDEV_VHS_DEMO_ROOT`, `SSHDEV_VHS_CONTAINER`, `SSHDEV_VHS_IMAGE`,
`SSHDEV_VHS_PORT`, `SSHDEV_VHS_DEST`, `SSHDEV_VHS_WORKSPACE`, and
`SSHDEV_VHS_NVIM_FROM` names remain valid. The `SSHDEV_SANDBOX_*` value wins,
then the legacy value, then the default.

## Workflow

1. Start or refresh the sandbox:

   ```bash
   bash scripts/setup-sandbox.sh --repo /path/to/sshdev.nvim
   ```

   The script is idempotent. It reuses a running container only when SSH with
   the current key succeeds; otherwise it rebuilds the image if the key label
   changed and recreates the container.

2. On a slow network, seed the remote Neovim release from an existing sandbox:

   ```bash
   bash scripts/setup-sandbox.sh --repo /path/to/sshdev.nvim \
     --nvim-from sshdev-sandbox
   ```

3. Verify SSH access:

   ```bash
   ssh -i "${SSHDEV_SANDBOX_ROOT:-${XDG_CACHE_HOME:-$HOME/.cache}/sshdev-sandbox}/id_ed25519" \
     -p 2223 \
     -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
     tester@127.0.0.1 'hostname; pwd'
   ```

4. Start a local Neovim against the demo HOME and attach:

   ```bash
   root=${SSHDEV_SANDBOX_ROOT:-${XDG_CACHE_HOME:-$HOME/.cache}/sshdev-sandbox}
   env -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u XDG_CACHE_HOME -u XDG_STATE_HOME \
     HOME="$root/home" nvim -u "$root/home/.config/nvim/init.lua"
   ```

   Then run `:SshDevConnect sandbox ~/proj/demo`, or the `--dest` and
   `--workspace` values used during setup.

## Cleanup

Stop the container when the sandbox is no longer needed:

```bash
docker rm -f "${SSHDEV_SANDBOX_CONTAINER:-sshdev-sandbox}"
```

Delete the demo HOME, keys, and build files only when a full rebuild is
intended:

```bash
rm -rf "${SSHDEV_SANDBOX_ROOT:-${XDG_CACHE_HOME:-$HOME/.cache}/sshdev-sandbox}"
```

## References

- `references/troubleshooting.md` — Docker/SSH startup, image/key rebuilds,
  port conflicts, remote Neovim seeding, and stale sandbox state.
