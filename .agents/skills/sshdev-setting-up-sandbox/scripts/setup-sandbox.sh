#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

REPO=${SSHDEV_REPO:-}
DEMO_ROOT=${SSHDEV_SANDBOX_ROOT:-${SSHDEV_VHS_DEMO_ROOT:-${XDG_CACHE_HOME:-$HOME/.cache}/sshdev-sandbox}}
CONTAINER=${SSHDEV_SANDBOX_CONTAINER:-${SSHDEV_VHS_CONTAINER:-sshdev-sandbox}}
IMAGE=${SSHDEV_SANDBOX_IMAGE:-${SSHDEV_VHS_IMAGE:-sshdev-sandbox-sshd}}
PORT=${SSHDEV_SANDBOX_PORT:-${SSHDEV_VHS_PORT:-2223}}
DEST=${SSHDEV_SANDBOX_DEST:-${SSHDEV_VHS_DEST:-sandbox}}
WORKSPACE=${SSHDEV_SANDBOX_WORKSPACE:-${SSHDEV_VHS_WORKSPACE:-}}
[[ -n "$WORKSPACE" ]] || WORKSPACE='~/proj/demo'
NVIM_FROM=${SSHDEV_SANDBOX_NVIM_FROM:-${SSHDEV_VHS_NVIM_FROM:-}}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: setup-sandbox.sh [options]

Prepare an isolated Docker sshd sandbox and demo HOME for sshdev.nvim.

Options:
  --repo PATH        sshdev.nvim checkout (or set SSHDEV_REPO)
  --demo-root PATH   sandbox root/demo HOME (default: cache/sshdev-sandbox)
  --container NAME   Docker container name (default: sshdev-sandbox)
  --image NAME       Docker image name (default: sshdev-sandbox-sshd)
  --port N           host loopback port (default: 2223)
  --dest NAME        sshdev destination name (default: sandbox)
  --workspace PATH   remote workspace (default: ~/proj/demo)
  --nvim-from NAME   copy nvim-bins from another running sandbox container
  -h, --help         show this help

Environment: SSHDEV_SANDBOX_* variables are preferred; SSHDEV_VHS_* names are
accepted for compatibility.
EOF
}

while (($#)); do
  case "$1" in
    --repo) REPO=$2; shift 2 ;;
    --demo-root) DEMO_ROOT=$2; shift 2 ;;
    --container) CONTAINER=$2; shift 2 ;;
    --image) IMAGE=$2; shift 2 ;;
    --port) PORT=$2; shift 2 ;;
    --dest) DEST=$2; shift 2 ;;
    --workspace) WORKSPACE=$2; shift 2 ;;
    --nvim-from) NVIM_FROM=$2; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

if [[ -z "$REPO" ]]; then
  REPO=$(git -C "$PWD" rev-parse --show-toplevel 2>/dev/null || true)
fi
[[ -n "$REPO" && -d "$REPO" ]] ||
  die "pass --repo <sshdev.nvim checkout> (or set SSHDEV_REPO)"
REPO=$(cd "$REPO" && pwd)
[[ -f "$REPO/lua/sshdev/init.lua" ]] ||
  die "$REPO does not look like an sshdev.nvim checkout"

for cmd in nvim docker rsync ssh ssh-keygen; do
  command -v "$cmd" >/dev/null 2>&1 || die "missing required command: $cmd"
done

[[ "$PORT" =~ ^[0-9]+$ ]] || die "--port must be numeric"
for pair in "demo root:$DEMO_ROOT" "destination:$DEST" "workspace:$WORKSPACE"; do
  name=${pair%%:*}
  value=${pair#*:}
  [[ -n "$value" ]] || die "$name must not be empty"
  case "$value" in
    *"'"*) die "$name must not contain a single quote" ;;
  esac
done
case "$WORKSPACE" in
  *[[:space:]]*) die "workspace must not contain whitespace" ;;
  "~/"* | /*) ;;
  *) die "workspace must be ~/... or an absolute remote path" ;;
esac
case "$DEST" in
  *[[:space:]]*) die "destination must not contain whitespace" ;;
esac

DEMO_ROOT=${DEMO_ROOT%/}
DEMO_HOME="$DEMO_ROOT/home"
DEMO_CONFIG="$DEMO_HOME/.config/nvim"
PLUGIN_DIR="$DEMO_CONFIG/pack/dev/start/sshdev.nvim"
KEY="$DEMO_ROOT/id_ed25519"
PUB="$KEY.pub"
BUILD_DIR="$DEMO_ROOT/sandbox"

mkdir -p "$PLUGIN_DIR" "$BUILD_DIR"

if [[ ! -f "$KEY" ]]; then
  ssh-keygen -q -t ed25519 -N '' -C sshdev-sandbox -f "$KEY"
fi
if [[ ! -f "$PUB" ]]; then
  ssh-keygen -y -f "$KEY" >"$PUB"
fi
chmod 600 "$KEY"
chmod 644 "$PUB"

cat >"$DEMO_CONFIG/init.lua" <<EOF
vim.opt.rtp:prepend(vim.fn.stdpath('config') .. '/pack/dev/start/sshdev.nvim')

vim.opt.number = true
vim.opt.termguicolors = true
vim.opt.laststatus = 3
vim.opt.cmdheight = 1
vim.opt.showcmd = true
vim.opt.scrolloff = 6
vim.opt.signcolumn = 'yes'
vim.opt.swapfile = false
vim.opt.shortmess:append('A')

function _G.SshdevDemoWhere()
  if vim.env.SSHDEV_REMOTE == '1' then
    return 'REMOTE  ' .. vim.fn.fnamemodify(vim.fn.getcwd(), ':~')
  end
  return 'LOCAL'
end
vim.opt.statusline = ' %f %m   |   %{v:lua.SshdevDemoWhere()}   |   sshdev.nvim demo '
vim.cmd.colorscheme('habamax')

vim.g.mapleader = ' '

require('sshdev').setup({
  host = '$DEST',
  remotes = { ['$DEST'] = 'tester@127.0.0.1:$PORT' },
  workspace = '$WORKSPACE',
  ssh_args = {
    '-i', '$KEY',
    '-o', 'StrictHostKeyChecking=no',
    '-o', 'UserKnownHostsFile=/dev/null',
  },
  reconnect = true,
})
EOF

cat >"$DEMO_ROOT/INTRO.md" <<'EOF'
# sshdev.nvim

Edit a remote project with **your local Neovim config**.

Connect to the sandbox at this remote workspace, edit a file there,
and reconnect to the restored remote session.
EOF

cat >"$BUILD_DIR/Dockerfile" <<'EOF'
FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      openssh-server curl tar ca-certificates passwd \
 && rm -rf /var/lib/apt/lists/*
RUN useradd -m -s /bin/sh tester \
 && mkdir -p /run/sshd /home/tester/.ssh /home/tester/proj/demo
COPY id_ed25519.pub /home/tester/.ssh/authorized_keys
RUN chown -R tester:tester /home/tester/.ssh /home/tester/proj \
 && chmod 700 /home/tester/.ssh \
 && chmod 600 /home/tester/.ssh/authorized_keys \
 && mkdir -p /etc/ssh/sshd_config.d \
 && printf 'PasswordAuthentication no\nPermitRootLogin no\n' \
      > /etc/ssh/sshd_config.d/sshdev.conf
EXPOSE 22
CMD ["/usr/sbin/sshd", "-D", "-e"]
EOF
cp "$PUB" "$BUILD_DIR/id_ed25519.pub"
chmod 644 "$BUILD_DIR/id_ed25519.pub"

rsync -a --delete --exclude .git "$REPO/" "$PLUGIN_DIR/"

KEY_ID=$(sha256sum "$PUB" | awk '{print $1}')
IMAGE_KEY_ID=$(docker image inspect \
  -f '{{ index .Config.Labels "sshdev-sandbox-key" }}' "$IMAGE" 2>/dev/null || true)
if [[ "$IMAGE_KEY_ID" != "$KEY_ID" ]]; then
  echo "building $IMAGE ..."
  docker build --network host --label "sshdev-sandbox-key=$KEY_ID" \
    -t "$IMAGE" "$BUILD_DIR"
fi

ssh_demo() {
  ssh -i "$KEY" \
    -o IdentitiesOnly=yes \
    -o BatchMode=yes \
    -o LogLevel=ERROR \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -p "$PORT" tester@127.0.0.1 "$@"
}

reuse=0
if [[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || true)" == "true" ]]; then
  if ssh_demo true >/dev/null 2>&1; then
    reuse=1
    echo "reusing container $CONTAINER on 127.0.0.1:$PORT"
  fi
fi
if [[ "$reuse" != 1 ]]; then
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  echo "starting container $CONTAINER on 127.0.0.1:$PORT ..."
  docker run -d --name "$CONTAINER" -p "127.0.0.1:$PORT:22" "$IMAGE" >/dev/null
fi

ready=0
for _ in $(seq 1 60); do
  if ssh_demo true >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 0.5
done
if [[ "$ready" != 1 ]]; then
  docker logs "$CONTAINER" 2>&1 | tail -20 >&2 || true
  die "sshd in $CONTAINER did not become reachable on 127.0.0.1:$PORT"
fi

REMOTE_HOME=$(ssh_demo 'printf %s "$HOME"')
[[ -n "$REMOTE_HOME" ]] || die "could not read the remote HOME"

if [[ -n "$NVIM_FROM" ]]; then
  [[ "$(docker inspect -f '{{.State.Running}}' "$NVIM_FROM" 2>/dev/null || true)" == "true" ]] ||
    die "--nvim-from container is not running: $NVIM_FROM"
  docker exec -u tester "$NVIM_FROM" sh -c 'test -d ~/.sshdev.nvim/nvim-bins' ||
    die "$NVIM_FROM has no ~/.sshdev.nvim/nvim-bins to copy"
  NVIM_VERSION=$(nvim --version | awk 'NR == 1 { print $2; exit }')
  docker exec -u tester "$NVIM_FROM" sh -c \
    'tar -C ~/.sshdev.nvim -cf - nvim-bins' |
    docker exec -i -u tester "$CONTAINER" sh -c \
      "mkdir -p '$REMOTE_HOME/.sshdev.nvim' && tar -C '$REMOTE_HOME/.sshdev.nvim' -xf -"
  docker exec -u tester "$CONTAINER" sh -c \
    "test -x ~/.sshdev.nvim/nvim-bins/$NVIM_VERSION/bin/nvim" ||
    die "seeded nvim-bins do not contain $NVIM_VERSION/bin/nvim"
  echo "seeded remote nvim-bins from $NVIM_FROM"
fi
case "$WORKSPACE" in
  "~/"*) WS_ABS="$REMOTE_HOME/${WORKSPACE#\~/}" ;;
  /*) WS_ABS="$WORKSPACE" ;;
esac
case "$WS_ABS" in
  *"'"*) die "remote workspace must not contain a single quote" ;;
esac

ssh_demo "mkdir -p '$WS_ABS/src'"
ssh_demo "cat > '$WS_ABS/README.md'" <<'EOF'
# demo-project

A small Python service that lives on the remote host.

Run it with:

    python3 src/app.py
EOF
ssh_demo "cat > '$WS_ABS/src/app.py'" <<'EOF'
from dataclasses import dataclass


@dataclass
class User:
    name: str
    email: str


def greet(user: User) -> str:
    return f"Hello, {user.name}!"


if __name__ == "__main__":
    print(greet(User("Ada", "ada@example.com")))
EOF

echo
echo "sandbox ready"
echo "  repo:      $REPO"
echo "  root:      $DEMO_ROOT"
echo "  container: $CONTAINER (127.0.0.1:$PORT)"
echo "  workspace: $WS_ABS"
echo "  ssh:       ssh -i '$KEY' -p '$PORT' tester@127.0.0.1"
echo "next: re-run this script after changing plugin code"
