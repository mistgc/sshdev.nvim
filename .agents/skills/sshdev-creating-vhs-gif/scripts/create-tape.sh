#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TEMPLATE="$SCRIPT_DIR/../assets/default.tape.tmpl"

TAPE=
OUTPUT=
DEMO_ROOT=${SSHDEV_SANDBOX_ROOT:-${SSHDEV_VHS_DEMO_ROOT:-${XDG_CACHE_HOME:-$HOME/.cache}/sshdev-sandbox}}
DEST=${SSHDEV_SANDBOX_DEST:-${SSHDEV_VHS_DEST:-sandbox}}
WORKSPACE=${SSHDEV_SANDBOX_WORKSPACE:-${SSHDEV_VHS_WORKSPACE:-}}
[[ -n "$WORKSPACE" ]] || WORKSPACE='~/proj/demo'
FORCE=0

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: create-tape.sh --tape PATH --output PATH [options]

Render the standard sshdev.nvim demo tape.

Options:
  --tape PATH        tape file to create
  --output PATH      GIF file the tape will produce
  --demo-root PATH   sandbox root/demo HOME (default: cache/sshdev-sandbox)
  --dest NAME        sshdev destination name (default: sandbox)
  --workspace PATH   remote workspace (default: ~/proj/demo)
  --force            overwrite an existing tape
  -h, --help         show this help
EOF
}

while (($#)); do
  case "$1" in
    --tape) TAPE=$2; shift 2 ;;
    --output) OUTPUT=$2; shift 2 ;;
    --demo-root) DEMO_ROOT=$2; shift 2 ;;
    --dest) DEST=$2; shift 2 ;;
    --workspace) WORKSPACE=$2; shift 2 ;;
    --force) FORCE=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

[[ -n "$TAPE" ]] || die "--tape is required"
[[ -n "$OUTPUT" ]] || die "--output is required"
[[ -f "$TEMPLATE" ]] || die "missing template: $TEMPLATE"
command -v python3 >/dev/null 2>&1 || die "python3 is required"

OUTPUT_BASENAME=$(basename "$OUTPUT")
[[ "$OUTPUT_BASENAME" != "." && "$OUTPUT_BASENAME" != "/" ]] ||
  die "--output must name a GIF file"
case "$OUTPUT_BASENAME" in
  *[[:space:]]*) die "GIF filename must not contain whitespace" ;;
esac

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
esac
case "$DEST" in
  *[[:space:]]*) die "destination must not contain whitespace" ;;
esac

if [[ -e "$TAPE" && "$FORCE" != 1 ]]; then
  die "refusing to overwrite $TAPE (pass --force)"
fi

mkdir -p "$(dirname "$TAPE")" "$(dirname "$OUTPUT")"

DEMO_ROOT=${DEMO_ROOT%/}
DEMO_HOME="$DEMO_ROOT/home"
DEMO_DIR="$DEMO_ROOT"

python3 - "$TEMPLATE" "$TAPE" "$OUTPUT_BASENAME" \
  "$DEMO_HOME" "$DEMO_DIR" "$DEST" "$WORKSPACE" <<'PY'
import sys
from pathlib import Path

template, tape, output_basename, demo_home, demo_dir, dest, workspace = sys.argv[1:]
text = Path(template).read_text()
values = {
    "OUTPUT_BASENAME": output_basename,
    "DEMO_HOME": demo_home,
    "DEMO_DIR": demo_dir,
    "DEST": dest,
    "WORKSPACE": workspace,
}
for key, value in values.items():
    text = text.replace("{{" + key + "}}", value)
if "{{" in text:
    raise SystemExit("unresolved template placeholder")
Path(tape).write_text(text)
PY

TAPE_ABS="$(cd "$(dirname "$TAPE")" && pwd)/$(basename "$TAPE")"
OUTPUT_ABS="$(cd "$(dirname "$OUTPUT")" && pwd)/$(basename "$OUTPUT")"

echo "created tape: $TAPE_ABS"
echo "gif output:   $OUTPUT_ABS"
echo "next: bash scripts/record-demo.sh --tape '$TAPE_ABS' --output '$OUTPUT_ABS'"
