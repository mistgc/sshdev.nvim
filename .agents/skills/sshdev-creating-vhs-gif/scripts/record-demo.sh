#!/usr/bin/env bash
set -euo pipefail

TAPE=
OUTPUT=
DEMO_ROOT=${SSHDEV_SANDBOX_ROOT:-${SSHDEV_VHS_DEMO_ROOT:-${XDG_CACHE_HOME:-$HOME/.cache}/sshdev-sandbox}}
CONTAINER=${SSHDEV_SANDBOX_CONTAINER:-${SSHDEV_VHS_CONTAINER:-sshdev-sandbox}}
PORT=${SSHDEV_SANDBOX_PORT:-${SSHDEV_VHS_PORT:-2223}}
DEST=${SSHDEV_SANDBOX_DEST:-${SSHDEV_VHS_DEST:-sandbox}}
WORKSPACE=${SSHDEV_SANDBOX_WORKSPACE:-${SSHDEV_VHS_WORKSPACE:-}}
[[ -n "$WORKSPACE" ]] || WORKSPACE='~/proj/demo'
PREWARM_FILE=${SSHDEV_VHS_PREWARM_FILE:-src/app.py}
PREWARM_TIMEOUT=${SSHDEV_VHS_PREWARM_TIMEOUT:-600}
SKIP_PREWARM=0
SKIP_RESET=0
KEEP_SERVER=0

PREWARM_TMUX=sshdev-vhs-prewarm
WS_KEY=

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: record-demo.sh --tape PATH --output PATH [options]

Reset the sandbox, prewarm a remote server, run VHS, and validate the GIF.

Options:
  --tape PATH          tape file to run
  --output PATH        GIF file the tape writes
  --demo-root PATH     sandbox root/demo HOME (default: cache/sshdev-sandbox)
  --container NAME     Docker container name (default: sshdev-sandbox)
  --port N             host loopback port (default: 2223)
  --dest NAME          sshdev destination name (default: sandbox)
  --workspace PATH     remote workspace (default: ~/proj/demo)
  --prewarm-file PATH  remote file to open before recording (default: src/app.py)
  --prewarm-timeout N  seconds to wait for attach (default: 600)
  --skip-prewarm       do not start/prewarm a remote server
  --skip-reset         do not rewrite the default src/app.py
  --keep-server        leave the remote server running after recording
  -h, --help           show this help
EOF
}

while (($#)); do
  case "$1" in
    --tape) TAPE=$2; shift 2 ;;
    --output) OUTPUT=$2; shift 2 ;;
    --demo-root) DEMO_ROOT=$2; shift 2 ;;
    --container) CONTAINER=$2; shift 2 ;;
    --port) PORT=$2; shift 2 ;;
    --dest) DEST=$2; shift 2 ;;
    --workspace) WORKSPACE=$2; shift 2 ;;
    --prewarm-file) PREWARM_FILE=$2; shift 2 ;;
    --prewarm-timeout) PREWARM_TIMEOUT=$2; shift 2 ;;
    --skip-prewarm) SKIP_PREWARM=1; shift ;;
    --skip-reset) SKIP_RESET=1; shift ;;
    --keep-server) KEEP_SERVER=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

[[ -n "$TAPE" ]] || die "--tape is required"
[[ -n "$OUTPUT" ]] || die "--output is required"
[[ -f "$TAPE" ]] || die "tape not found: $TAPE"
[[ "$PORT" =~ ^[0-9]+$ ]] || die "--port must be numeric"
[[ "$PREWARM_TIMEOUT" =~ ^[0-9]+$ ]] || die "--prewarm-timeout must be numeric"
case "$PREWARM_FILE" in
  *[[:space:]]*) die "--prewarm-file must not contain whitespace" ;;
esac
case "$DEST" in
  *[[:space:]]*) die "--dest must not contain whitespace" ;;
esac
case "$WORKSPACE" in
  *[[:space:]]*) die "--workspace must not contain whitespace" ;;
esac

for cmd in docker ssh tmux ffprobe ffmpeg; do
  command -v "$cmd" >/dev/null 2>&1 || die "missing required command: $cmd"
done

VHS_BIN=${SSHDEV_VHS_BIN:-}
if [[ -z "$VHS_BIN" ]]; then
  if command -v vhs >/dev/null 2>&1; then
    VHS_BIN=$(command -v vhs)
  elif [[ -x "$HOME/go/bin/vhs" ]]; then
    VHS_BIN="$HOME/go/bin/vhs"
  else
    die "vhs not found; install it or set SSHDEV_VHS_BIN"
  fi
fi

DEMO_ROOT=${DEMO_ROOT%/}
DEMO_HOME="$DEMO_ROOT/home"
INIT_LUA="$DEMO_HOME/.config/nvim/init.lua"
KEY="$DEMO_ROOT/id_ed25519"
[[ -f "$INIT_LUA" && -f "$KEY" ]] ||
  die "demo HOME/key not found; run the sshdev-setting-up-sandbox skill's setup-sandbox.sh first"

if [[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || true)" != "true" ]]; then
  die "container $CONTAINER is not running; run the sshdev-setting-up-sandbox skill's setup-sandbox.sh first"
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

REMOTE_HOME=$(ssh_demo 'printf %s "$HOME"') ||
  die "cannot reach the sandbox over SSH"
case "$WORKSPACE" in
  "~/"*) WS_ABS="$REMOTE_HOME/${WORKSPACE#\~/}" ;;
  /*) WS_ABS="$WORKSPACE" ;;
  *) die "--workspace must be ~/... or absolute" ;;
esac
case "$WS_ABS" in
  *"'"*) die "remote workspace must not contain a single quote" ;;
esac
WS_KEY=$(printf '%s' "$WS_ABS" | sed 's#^/##; s#/#-#g')
[[ -n "$WS_KEY" ]] || die "could not derive the workspace profile key"

mkdir -p "$(dirname "$OUTPUT")"
OUTPUT_DIR=$(cd "$(dirname "$OUTPUT")" && pwd)
OUTPUT_ABS="$OUTPUT_DIR/$(basename "$OUTPUT")"
TAPE_ABS="$(cd "$(dirname "$TAPE")" && pwd)/$(basename "$TAPE")"

TAPE_OUTPUT=$(awk '/^Output[[:space:]]/{print $2; exit}' "$TAPE_ABS")
[[ -n "$TAPE_OUTPUT" ]] || die "tape has no Output line: $TAPE_ABS"
[[ "$TAPE_OUTPUT" == "$(basename "$OUTPUT_ABS")" ]] ||
  die "tape Output '$TAPE_OUTPUT' does not match requested GIF '$(basename "$OUTPUT_ABS")'"

cleanup() {
  local status=$?
  trap - EXIT
  tmux kill-session -t "$PREWARM_TMUX" 2>/dev/null || true
  if [[ "$KEEP_SERVER" != 1 ]]; then
    docker exec -u tester "$CONTAINER" sh -c '
      for p in $(ps -eo pid,args | grep "nvim --headless" | grep -v grep | awk "{print \$1}"); do
        kill "$p" 2>/dev/null || true
      done
    ' >/dev/null 2>&1 || true
    if [[ -n "$WS_KEY" ]]; then
      docker exec -u tester "$CONTAINER" sh -c "
        for ws in ~/.sshdev.nvim/workspace-profiles/*${WS_KEY}--; do
          [ -d \"\$ws\" ] || continue
          rm -f \"\$ws\"/server.pid \"\$ws\"/server.addr
        done
      " >/dev/null 2>&1 || true
    fi
  fi
  exit "$status"
}
trap cleanup EXIT

echo "resetting remote state ..."
docker exec -u tester "$CONTAINER" sh -c '
  for p in $(ps -eo pid,args | grep "nvim --headless" | grep -v grep | awk "{print \$1}"); do
    kill "$p" 2>/dev/null || true
  done
  sleep 1
' >/dev/null 2>&1 || true
docker exec -u tester "$CONTAINER" sh -c "
  for ws in ~/.sshdev.nvim/workspace-profiles/*${WS_KEY}--; do
    [ -d \"\$ws\" ] || continue
    rm -f \"\$ws\"/session.vim \"\$ws\"/server.pid \"\$ws\"/server.addr \"\$ws\"/server.log
  done
" >/dev/null

if [[ "$SKIP_RESET" != 1 ]]; then
  ssh_demo "mkdir -p '$WS_ABS/src'"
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
fi

if [[ "$SKIP_PREWARM" != 1 ]]; then
  echo "prewarming remote server ..."
  tmux kill-session -t "$PREWARM_TMUX" 2>/dev/null || true
  tmux new-session -d -s "$PREWARM_TMUX" -x 110 -y 32 \
    "env -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u XDG_CACHE_HOME -u XDG_STATE_HOME HOME='$DEMO_HOME' TERM=xterm-256color nvim -u '$INIT_LUA' '$DEMO_ROOT/INTRO.md'"
  sleep 1.5
  tmux send-keys -t "$PREWARM_TMUX" ":SshDevConnect $DEST $WORKSPACE" Enter

  attached=0
  deadline=$((SECONDS + PREWARM_TIMEOUT))
  while ((SECONDS < deadline)); do
    if tmux capture-pane -p -t "$PREWARM_TMUX" 2>/dev/null | grep -q 'REMOTE'; then
      attached=1
      break
    fi
    sleep 0.3
  done
  if [[ "$attached" != 1 ]]; then
    tmux capture-pane -p -S -80 -t "$PREWARM_TMUX" >&2 || true
    die "prewarm did not attach within ${PREWARM_TIMEOUT}s (pane above)"
  fi

  tmux send-keys -t "$PREWARM_TMUX" ":e $PREWARM_FILE" Enter
  sleep 1.2
  tmux send-keys -t "$PREWARM_TMUX" ':detach' Enter
  sleep 2
  tmux kill-session -t "$PREWARM_TMUX" 2>/dev/null || true

  docker exec -u tester "$CONTAINER" sh -c \
    'ps -eo args | grep "nvim --headless" | grep -v grep >/dev/null' ||
    die "prewarm did not leave a remote nvim server running"
  session=$(docker exec -u tester "$CONTAINER" sh -c \
    "ls ~/.sshdev.nvim/workspace-profiles/*${WS_KEY}--/session.vim 2>/dev/null | head -n1" || true)
  [[ -z "$session" ]] || die "prewarm unexpectedly saved a session: $session"
fi

echo "recording $OUTPUT_ABS ..."
(
  cd "$OUTPUT_DIR"
  "$VHS_BIN" "$TAPE_ABS"
)
[[ -s "$OUTPUT_ABS" ]] || die "VHS did not create $OUTPUT_ABS"

duration=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$OUTPUT_ABS")
[[ "$duration" =~ ^[0-9.]+$ ]] || die "could not read GIF duration"
awk -v d="$duration" 'BEGIN { exit !(d > 3) }' ||
  die "GIF is too short: ${duration}s"

echo
ffprobe -v error \
  -show_entries format=duration,size \
  -show_entries stream=width,height,nb_frames \
  -of default=nw=1 "$OUTPUT_ABS"

VERIFY_DIR="$DEMO_ROOT/verify"
mkdir -p "$VERIFY_DIR/frames"
rm -f "$VERIFY_DIR"/frames/frame-*.png
ffmpeg -v error -y -i "$OUTPUT_ABS" -vf 'select=eq(n\,0)' -vframes 1 "$VERIFY_DIR/first.png"
ffmpeg -v error -y -sseof -0.3 -i "$OUTPUT_ABS" -vframes 1 "$VERIFY_DIR/last.png"
ffmpeg -v error -y -i "$OUTPUT_ABS" -vf 'fps=1/2' "$VERIFY_DIR/frames/frame-%02d.png"
if command -v montage >/dev/null 2>&1; then
  montage "$VERIFY_DIR"/frames/frame-*.png \
    -tile 4x -geometry 550x325+2+2 "$VERIFY_DIR/montage.png"
fi

echo
echo "verification frames:"
echo "  first:   $VERIFY_DIR/first.png"
echo "  last:    $VERIFY_DIR/last.png"
if [[ -f "$VERIFY_DIR/montage.png" ]]; then
  echo "  montage: $VERIFY_DIR/montage.png"
fi
