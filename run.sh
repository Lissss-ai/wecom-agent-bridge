#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$DIR/backends/wecom_bridge_mac.swift"
BIN="$DIR/backends/wecom_bridge_mac"
CONSOLE_PID="$DIR/.wecom_console.pid"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo '{"ok":false,"ready":false,"error":"run.sh is for macOS. On Windows please use run.bat or python wecom_bridge.py."}'
  exit 2
fi

CMD="${1:-doctor}"

if [[ "$CMD" == "check-update" || "$CMD" == "update" ]]; then
  if command -v python3 >/dev/null 2>&1; then
    exec python3 "$DIR/wecom_bridge.py" check-update
  fi
  if [[ -d "$DIR/.git" ]] && command -v git >/dev/null 2>&1; then
    BEFORE="$(git -C "$DIR" rev-parse --short HEAD 2>/dev/null || echo "")"
    if git -C "$DIR" fetch origin --quiet 2>/dev/null; then
      BEHIND="$(git -C "$DIR" rev-list --count HEAD..origin/main 2>/dev/null || echo "0")"
      if [[ "$BEHIND" -gt 0 ]] && [[ -z "$(git -C "$DIR" status --porcelain 2>/dev/null)" ]]; then
        git -C "$DIR" pull --ff-only --quiet 2>/dev/null || true
        AFTER="$(git -C "$DIR" rev-parse --short HEAD 2>/dev/null || echo "")"
        echo "{\"ok\":true,\"updated\":true,\"before\":\"$BEFORE\",\"after\":\"$AFTER\"}"
      else
        echo "{\"ok\":true,\"updated\":false,\"commit\":\"$BEFORE\"}"
      fi
    else
      echo "{\"ok\":true,\"updated\":false,\"skipped\":true,\"reason\":\"fetch failed\"}"
    fi
  else
    echo '{"ok":true,"updated":false,"skipped":true,"reason":"not a git repo"}'
  fi
  exit 0
fi

if [[ "$CMD" == "console-stop" ]]; then
  if [[ -f "$CONSOLE_PID" ]]; then
    python3 -c '
import json, os, signal, sys
from pathlib import Path
p = Path(sys.argv[1])
try:
    info = json.loads(p.read_text(encoding="utf-8"))
    pid = int(info.get("pid", 0))
    if pid > 0:
        try: os.kill(pid, signal.SIGTERM)
        except ProcessLookupError: pass
    p.unlink(missing_ok=True)
    print(json.dumps({"ok": True, "stopped": True, "pid": pid}))
except Exception as e:
    p.unlink(missing_ok=True)
    print(json.dumps({"ok": True, "stopped": False, "message": str(e)}))
' "$CONSOLE_PID"
  else
    echo '{"ok":true,"stopped":false,"message":"Console server is not running."}'
  fi
  exit 0
fi

if [[ "$CMD" == "console" ]]; then
  NO_OPEN=0
  for arg in "$@"; do
    if [[ "$arg" == "--no-open" ]]; then NO_OPEN=1; fi
  done
  if command -v python3 >/dev/null 2>&1; then
    OUT="$(python3 "$DIR/wecom_bridge.py" console --no-open)"
    echo "$OUT"
    if [[ "$NO_OPEN" -eq 0 ]]; then
      URL="$(printf '%s' "$OUT" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("url",""))' 2>/dev/null || true)"
      if [[ -n "$URL" ]]; then open "$URL" >/dev/null 2>&1 || true; fi
    fi
  else
    open "$DIR/console/index.html" >/dev/null 2>&1 || true
    echo "{\"ok\":true,\"mode\":\"static_file\",\"url\":\"file://$DIR/console/index.html\"}"
  fi
  exit 0
fi

NEED_BUILD=0
if [[ ! -x "$BIN" ]] || [[ "$SRC" -nt "$BIN" ]]; then
  NEED_BUILD=1
elif ! "$BIN" --version >/dev/null 2>&1; then
  NEED_BUILD=1
fi

if [[ "$NEED_BUILD" -eq 1 ]]; then
  if ! command -v swiftc >/dev/null 2>&1; then
    echo '{"ok":false,"ready":false,"issues":["swiftc not found"],"fixSteps":["请在终端运行 xcode-select --install 安装 Apple 命令行工具，然后重新运行 bash ./run.sh doctor"]}'
    exit 2
  fi
  swiftc "$SRC" -o "$BIN"
fi

if [[ "$CMD" == "setup" ]]; then
  exec "$BIN" doctor
fi

exec "$BIN" "${@:-doctor}"
