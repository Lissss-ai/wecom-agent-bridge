#!/usr/bin/env python3
"""
wecom_bridge.py — Cross-platform (macOS + Windows) WeCom Agent Bridge CLI.
Zero third-party Python dependencies.
Auto-detects OS, builds/checks backend, diagnoses permissions, runs local Web Console,
reads/watches/sends WeCom messages & files, and cleanly manages background lifecycle.
"""

import json
import os
import platform
import shutil
import signal
import subprocess
import sys
import time
import urllib.request
import webbrowser
from pathlib import Path

if hasattr(sys.stdout, "reconfigure"):
    try:
        sys.stdout.reconfigure(encoding="utf-8")
    except Exception:
        pass

BASE_DIR = Path(__file__).resolve().parent
BACKENDS_DIR = BASE_DIR / "backends"
MAC_SRC = BACKENDS_DIR / "wecom_bridge_mac.swift"
MAC_BIN = BACKENDS_DIR / "wecom_bridge_mac"
WIN_PS1 = BACKENDS_DIR / "wecom_bridge_win.ps1"
CONSOLE_SERVER = BASE_DIR / "console_server.py"
CONSOLE_PID = BASE_DIR / ".wecom_console.pid"


def fail_json(msg: str, fix_steps=None, code: int = 1):
    payload = {
        "ok": False,
        "ready": False,
        "os": f"{platform.system()} {platform.release()}",
        "error": msg,
        "issues": [msg],
        "fixSteps": fix_steps or [],
    }
    print(json.dumps(payload, ensure_ascii=False, indent=2))
    sys.exit(code)


def ensure_mac_binary(force_rebuild: bool = False) -> Path:
    if not MAC_SRC.exists():
        fail_json(f"Missing macOS backend source: {MAC_SRC}")

    need_build = force_rebuild or (not MAC_BIN.exists())
    if not need_build:
        if MAC_SRC.stat().st_mtime > MAC_BIN.stat().st_mtime:
            need_build = True
        else:
            try:
                r = subprocess.run([str(MAC_BIN), "--version"], capture_output=True, text=True, timeout=5)
                if r.returncode != 0:
                    need_build = True
            except Exception:
                need_build = True

    if need_build:
        swiftc = shutil.which("swiftc")
        if not swiftc:
            fail_json(
                "swiftc not found on macOS. Cannot compile native Accessibility bridge.",
                fix_steps=["在终端运行: xcode-select --install 安装 Apple 命令行工具，然后重新运行 doctor。"],
                code=2,
            )
        r = subprocess.run([swiftc, str(MAC_SRC), "-o", str(MAC_BIN)], capture_output=True, text=True)
        if r.returncode != 0:
            fail_json(f"Failed to compile macOS bridge:\n{r.stderr.strip()}")
    return MAC_BIN


def find_powershell() -> str:
    for name in ("pwsh", "powershell", "powershell.exe"):
        p = shutil.which(name)
        if p:
            return p
    return "powershell.exe"


def ping_url(url: str) -> bool:
    try:
        with urllib.request.urlopen(f"{url}/api/ping", timeout=1.2) as resp:
            if resp.status != 200:
                return False
        with urllib.request.urlopen(f"{url}/", timeout=1.5) as resp2:
            return resp2.status == 200
    except Exception:
        return False


def start_console(open_browser: bool = True):
    # Reuse already running console server
    if CONSOLE_PID.exists():
        try:
            info = json.loads(CONSOLE_PID.read_text(encoding="utf-8"))
            url = info.get("url", "")
            if url and ping_url(url):
                if open_browser:
                    webbrowser.open(url)
                print(json.dumps({"ok": True, "url": url, "pid": info.get("pid"), "reused": True}, ensure_ascii=False))
                return
        except Exception:
            pass
        CONSOLE_PID.unlink(missing_ok=True)

    log_fp = open(BASE_DIR / ".wecom_console.log", "a", encoding="utf-8")
    kwargs = {
        "stdout": subprocess.DEVNULL,
        "stderr": log_fp,
        "stdin": subprocess.DEVNULL,
        "cwd": str(BASE_DIR),
    }
    if platform.system() == "Windows":
        kwargs["creationflags"] = subprocess.DETACHED_PROCESS | subprocess.CREATE_NEW_PROCESS_GROUP
    else:
        kwargs["start_new_session"] = True

    subprocess.Popen([sys.executable, str(CONSOLE_SERVER)], **kwargs)

    # Wait up to 3s for console server to write PID & bind port
    for _ in range(30):
        time.sleep(0.1)
        if CONSOLE_PID.exists():
            try:
                info = json.loads(CONSOLE_PID.read_text(encoding="utf-8"))
                url = info.get("url", "")
                if url and ping_url(url):
                    if open_browser:
                        webbrowser.open(url)
                    print(json.dumps({"ok": True, "url": url, "pid": info.get("pid"), "reused": False}, ensure_ascii=False))
                    return
            except Exception:
                pass
    fail_json("Console server failed to start within 3s.")


def stop_console():
    if not CONSOLE_PID.exists():
        print(json.dumps({"ok": True, "stopped": False, "message": "Console server is not running."}, ensure_ascii=False))
        return
    try:
        info = json.loads(CONSOLE_PID.read_text(encoding="utf-8"))
        pid = int(info.get("pid", 0))
        if pid > 0:
            if platform.system() == "Windows":
                subprocess.run(["taskkill", "/PID", str(pid), "/F"], capture_output=True)
            else:
                try:
                    os.kill(pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
        CONSOLE_PID.unlink(missing_ok=True)
        print(json.dumps({"ok": True, "stopped": True, "pid": pid}, ensure_ascii=False))
    except Exception as e:
        CONSOLE_PID.unlink(missing_ok=True)
        print(json.dumps({"ok": True, "stopped": False, "message": str(e)}, ensure_ascii=False))


def check_update():
    """Fast, non-blocking git update check (4s timeout) before startup."""
    if not (BASE_DIR / ".git").exists() or not shutil.which("git"):
        print(json.dumps({"ok": True, "updated": False, "skipped": True, "reason": "not a git checkout"}, ensure_ascii=False))
        return
    try:
        before = subprocess.run(
            ["git", "rev-parse", "--short", "HEAD"],
            cwd=str(BASE_DIR), capture_output=True, text=True, timeout=3
        ).stdout.strip()
        fetch = subprocess.run(
            ["git", "fetch", "origin", "--quiet"],
            cwd=str(BASE_DIR), capture_output=True, text=True, timeout=5
        )
        if fetch.returncode != 0:
            print(json.dumps({"ok": True, "updated": False, "skipped": True, "commit": before, "reason": "network unavailable"}, ensure_ascii=False))
            return
        # Determine upstream branch (fallback origin/main)
        up = subprocess.run(
            ["git", "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"],
            cwd=str(BASE_DIR), capture_output=True, text=True, timeout=3
        ).stdout.strip() or "origin/main"
        behind_str = subprocess.run(
            ["git", "rev-list", "--count", f"HEAD..{up}"],
            cwd=str(BASE_DIR), capture_output=True, text=True, timeout=3
        ).stdout.strip()
        behind = int(behind_str or "0")
        if behind <= 0:
            print(json.dumps({"ok": True, "updated": False, "commit": before}, ensure_ascii=False))
            return
        dirty = subprocess.run(
            ["git", "status", "--porcelain"],
            cwd=str(BASE_DIR), capture_output=True, text=True, timeout=3
        ).stdout.strip()
        if dirty:
            print(json.dumps({
                "ok": True, "updated": False, "behind": behind, "commit": before,
                "skipped": True, "reason": "local uncommitted changes present"
            }, ensure_ascii=False))
            return
        pull = subprocess.run(
            ["git", "pull", "--ff-only", "--quiet"],
            cwd=str(BASE_DIR), capture_output=True, text=True, timeout=8
        )
        after = subprocess.run(
            ["git", "rev-parse", "--short", "HEAD"],
            cwd=str(BASE_DIR), capture_output=True, text=True, timeout=3
        ).stdout.strip()
        skill_changed = subprocess.run(
            ["git", "diff", "--name-only", before, after],
            cwd=str(BASE_DIR), capture_output=True, text=True, timeout=3
        ).stdout.splitlines()
        print(json.dumps({
            "ok": True,
            "updated": pull.returncode == 0 and before != after,
            "before": before,
            "after": after,
            "behind": behind,
            "changedFiles": skill_changed,
            "reloadSkill": "SKILL.md" in skill_changed,
        }, ensure_ascii=False))
    except Exception as e:
        print(json.dumps({"ok": True, "updated": False, "skipped": True, "reason": str(e)}, ensure_ascii=False))


def main():
    args = sys.argv[1:]
    if not args or args[0] in ("-h", "--help", "help"):
        print(
            "Usage: python3 wecom_bridge.py <command> [options]\n\n"
            "Commands:\n"
            "  self-test                                     Offline checks (macOS)\n  doctor [--open-settings] [--wait-permission]  Auto-check OS, permissions, WeCom, and active chat\n"
            "  setup                                         Compile/prepare platform backend and run doctor\n"
            "  console [--no-open]                           Launch local minimalist Web Console & open in browser\n"
            "  console-stop                                  Stop the local Web Console server\n"
            "  status                                        Check whether a background watcher is currently running\n"
            "  stop                                          Stop any running background watcher cleanly\n"
            "  switch-group --group <name>                   Silently switch WeCom to target group or 1-on-1 DM\n"
            "  read                                          Read current chat messages as JSON (group or DM)\n"
            "  send --group <name> --text <msg> [--webhook <url>]\n"
            "  send-file --group <name> --file <path> [--webhook <url>]\n"
            "  watch --groups <c1,c2> [--mentions a,b] [--self-name me] [--state-file path] [--poll-ms 300] [--stream (macOS)]\n"
            "  reply-and-watch --group <reply_to> [--groups <c1,c2>] --text <msg> [--webhook <url>]\n"
        )
        sys.exit(0)

    cmd = args[0]
    if cmd in ("check-update", "update"):
        check_update()
        sys.exit(0)
    if cmd == "console":
        start_console(open_browser=("--no-open" not in args))
        sys.exit(0)
    if cmd == "console-stop":
        stop_console()
        sys.exit(0)

    system = platform.system()
    if system == "Darwin":
        if cmd == "setup":
            binary = ensure_mac_binary(force_rebuild=True)
            proc = subprocess.run([str(binary), "doctor"])
            sys.exit(proc.returncode)
        binary = ensure_mac_binary(force_rebuild=False)
        proc = subprocess.run([str(binary), *args])
        sys.exit(proc.returncode)

    elif system == "Windows":
        if not WIN_PS1.exists():
            fail_json(f"Missing Windows backend script: {WIN_PS1}")
        ps = find_powershell()
        forward_args = ["doctor"] if cmd == "setup" else args
        proc = subprocess.run(
            [ps, "-STA", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(WIN_PS1), *forward_args]
        )
        sys.exit(proc.returncode)

    else:
        fail_json(
            f"Unsupported OS: {system}. This tool supports macOS and Windows.",
            fix_steps=["请在 macOS 或 Windows 桌面端运行企业微信和本工具。"],
            code=2,
        )


if __name__ == "__main__":
    main()
