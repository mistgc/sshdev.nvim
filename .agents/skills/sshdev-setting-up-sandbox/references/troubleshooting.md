# Troubleshooting the sshdev sandbox

## Docker or SSH setup failures

- If the container exists but SSH is rejected, the image was probably built
  with an older public key. `scripts/setup-sandbox.sh` detects the key label
  mismatch, rebuilds the image, and recreates its own container.
- If the port is busy, pass `--port <free-port>` to `setup-sandbox.sh` and use
  the same `--port` in the consuming workflow.
- Check container logs with `docker logs <container>` when SSH never comes up.
- The sandbox needs outbound network access to download the remote Neovim
  release on first use.
- The setup requires `nvim`, `docker`, `rsync`, `ssh`, and `ssh-keygen` on the
  host, plus permission to use the Docker daemon.

## Remote Neovim is slow to install

A first attach downloads Neovim inside the container and can take several
minutes. Seed `~/.sshdev.nvim/nvim-bins` from a running sandbox instead:

```bash
bash scripts/setup-sandbox.sh --repo /path/to/sshdev.nvim \
  --nvim-from <running-sandbox-container>
```

The source container must be running and must already contain
`~/.sshdev.nvim/nvim-bins`, and the local and source Neovim versions must
match.

## Stale remote server state

**Symptom:** `:SshDevConnect` reports “the remote server is running but its
listen address is unknown”, or a prewarm loop never sees `REMOTE`.

The workspace profile has stale `server.pid` / `server.addr` files, or an old
headless server is still alive. Stop the remote server before removing state:

```bash
docker exec -u tester "${SSHDEV_SANDBOX_CONTAINER:-sshdev-sandbox}" sh -c '
  for p in $(ps -eo pid,args | grep "nvim --headless" | grep -v grep | awk "{print \$1}"); do
    kill "$p" 2>/dev/null || true
  done
'
```

Then remove the transient files from the matching workspace profile:

```bash
docker exec -u tester "${SSHDEV_SANDBOX_CONTAINER:-sshdev-sandbox}" sh -c '
  for ws in ~/.sshdev.nvim/workspace-profiles/*; do
    [ -d "$ws" ] || continue
    rm -f "$ws"/session.vim "$ws"/server.pid "$ws"/server.addr "$ws"/server.log
  done
'
```

## Reusing containers safely

The setup reuses a running container only when SSH with the current key works.
When switching keys, containers, images, or ports, prefer recreating the
container explicitly:

```bash
docker rm -f "${SSHDEV_SANDBOX_CONTAINER:-sshdev-sandbox}"
bash scripts/setup-sandbox.sh --repo /path/to/sshdev.nvim
```

VHS recording problems such as wait timeouts and GIF frame validation are
documented in `../../sshdev-creating-vhs-gif/references/troubleshooting.md`.
