#!/usr/bin/env python3
"""
console_server.py — Lightweight local HTTP server for WeCom Agent Bridge Web Console.
Zero third-party dependencies (Python 3 standard library only).
Serves console/index.html and exposes local JSON APIs for live status, doctor, chat preview, and one-click stop.
"""

import json
import os
import platform
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
CONSOLE_HTML = BASE_DIR / "console" / "index.html"
PID_FILE = BASE_DIR / ".wecom_console.pid"
LOG_FILE = BASE_DIR / ".wecom_console.log"
RULES_FILE = BASE_DIR / ".wecom_console_rules.json"
RUNTIME_RULES_FILE = BASE_DIR / ".wecom_runtime_rules.json"
CONFIG_FILE = BASE_DIR / ".wecom_config.json"
BRIDGE_PY = BASE_DIR / "wecom_bridge.py"
CACHED_HTML = CONSOLE_HTML.read_bytes() if CONSOLE_HTML.exists() else None


def find_free_port(preferred: int = 18765) -> int:
    for port in range(preferred, preferred + 40):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                s.bind(("127.0.0.1", port))
                return port
            except OSError:
                continue
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def run_bridge(args, timeout: int = 12):
    system = platform.system()
    if system == "Darwin":
        cmd = ["bash", str(BASE_DIR / "run.sh"), *args]
    elif system == "Windows":
        cmd = ["cmd", "/c", str(BASE_DIR / "run.bat"), *args]
    else:
        cmd = [sys.executable, str(BRIDGE_PY), *args]
    try:
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
            cwd=str(BASE_DIR),
        )
        out = (proc.stdout or "").strip()
        if out:
            try:
                return json.loads(out), proc.returncode
            except json.JSONDecodeError:
                return {"ok": False, "raw": out, "stderr": proc.stderr}, proc.returncode
        return {"ok": False, "error": (proc.stderr or "Empty output").strip()}, proc.returncode
    except Exception as e:
        return {"ok": False, "error": str(e)}, 1


def load_saved_rules():
    if RULES_FILE.exists():
        try:
            return json.loads(RULES_FILE.read_text(encoding="utf-8"))
        except Exception:
            pass
    return []


def save_rules(rules):
    RULES_FILE.write_text(json.dumps(rules, ensure_ascii=False, indent=2), encoding="utf-8")


def load_runtime_rules():
    if RUNTIME_RULES_FILE.exists():
        try:
            return json.loads(RUNTIME_RULES_FILE.read_text(encoding="utf-8"))
        except Exception:
            pass
    return None


def save_runtime_rules(cfg):
    tmp = RUNTIME_RULES_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(cfg, ensure_ascii=False, indent=2), encoding="utf-8")
    tmp.replace(RUNTIME_RULES_FILE)


# Hysteresis cache prevents UI flickering when WeCom momentarily redraws or AX IPC contends
_cache_lock = threading.Lock()
_doctor_cache = {"ts": 0.0, "data": None, "good": None, "failures": 0}
_messages_cache = {"group": None, "messages": []}


def get_doctor_cached(force: bool = False):
    now = time.time()
    with _cache_lock:
        if not force and _doctor_cache["data"] is not None and (now - _doctor_cache["ts"] < 5.0):
            return _doctor_cache["data"]
    args = ["doctor"] if force else ["doctor", "--fast"]
    data, _ = run_bridge(args, timeout=8)
    with _cache_lock:
        is_valid = isinstance(data, dict) and data.get("ok") is True and ("accessibilityTrusted" in data or "isElevated" in data)
        if is_valid and data.get("ready"):
            _doctor_cache["ts"] = time.time()
            _doctor_cache["data"] = data
            _doctor_cache["good"] = data
            _doctor_cache["failures"] = 0
            return data
        # Transient glitch / chat-switch frame: keep last good snapshot up to 2 misses unless forced
        _doctor_cache["failures"] += 1
        if not force and _doctor_cache["good"] is not None and _doctor_cache["failures"] < 3:
            _doctor_cache["ts"] = time.time()
            return _doctor_cache["good"]
        _doctor_cache["ts"] = time.time()
        _doctor_cache["data"] = data
        return data


class ConsoleHandler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return  # Keep terminal clean

    def send_json(self, obj, status: int = 200):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def read_json_body(self):
        length = int(self.headers.get("Content-Length", "0") or "0")
        if length <= 0:
            return {}
        raw = self.rfile.read(length)
        try:
            return json.loads(raw.decode("utf-8"))
        except Exception:
            return {}

    def do_GET(self):
        try:
            self._handle_get()
        except Exception as e:
            try:
                import traceback
                with LOG_FILE.open("a", encoding="utf-8") as f:
                    f.write(f"[GET {self.path}] {traceback.format_exc()}\n")
            except Exception:
                pass
            try:
                self.send_json({"ok": False, "error": str(e)}, 500)
            except Exception:
                pass

    def _handle_get(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path

        if path in ("/", "/index.html"):
            html = None
            try:
                if CONSOLE_HTML.exists():
                    html = CONSOLE_HTML.read_bytes()
            except Exception:
                html = CACHED_HTML
            if not html:
                html = CACHED_HTML
            if not html:
                self.send_error(404, "console/index.html not found")
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(html)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Connection", "close")
            self.end_headers()
            chunk_size = 8192
            for i in range(0, len(html), chunk_size):
                self.wfile.write(html[i : i + chunk_size])
            self.wfile.flush()
            return

        if path == "/api/ping":
            self.send_json({"ok": True, "pid": os.getpid(), "baseDir": str(BASE_DIR)})
            return

        if path == "/api/state":
            doctor = get_doctor_cached(force=False)
            status, _ = run_bridge(["status"], timeout=5)
            messages = []
            active_group = doctor.get("activeGroup") if isinstance(doctor, dict) else None
            if isinstance(doctor, dict) and doctor.get("ready") and active_group:
                read_data, _ = run_bridge(["read", "--group", active_group], timeout=6)
                if isinstance(read_data, dict) and read_data.get("ok"):
                    messages = (read_data.get("messages") or [])[-12:]
                    with _cache_lock:
                        _messages_cache["group"] = active_group
                        _messages_cache["messages"] = messages
                else:
                    with _cache_lock:
                        if _messages_cache["group"] == active_group:
                            messages = _messages_cache["messages"]
            self.send_json({
                "ok": True,
                "connected": True,
                "baseDir": str(BASE_DIR),
                "platform": platform.system(),
                "doctor": doctor,
                "status": status,
                "runtimeRules": load_runtime_rules(),
                "messages": messages,
                "savedRules": load_saved_rules(),
            })
            return

        self.send_error(404, "Not Found")

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        body = self.read_json_body()

        if path == "/api/doctor":
            open_settings = bool(body.get("openSettings", False))
            args = ["doctor", "--open-settings"] if open_settings else ["doctor"]
            data, _ = run_bridge(args)
            with _cache_lock:
                _doctor_cache["ts"] = time.time()
                _doctor_cache["data"] = data
            self.send_json({"ok": True, "doctor": data})
            return

        if path == "/api/stop":
            data, _ = run_bridge(["stop"])
            self.send_json(data)
            return

        if path == "/api/watch-config":
            trigger_mode = str(body.get("triggerMode") or "default").strip()
            if trigger_mode not in ("default", "keywords", "all"):
                trigger_mode = "default"
            raw_mentions = body.get("mentions")
            if isinstance(raw_mentions, str):
                mentions = [x.strip() for x in raw_mentions.replace("，", ",").split(",") if x.strip()]
            elif isinstance(raw_mentions, list):
                mentions = [str(x).strip() for x in raw_mentions if str(x).strip()]
            else:
                mentions = []
            self_name = str(body.get("selfName") or "").strip()
            dm_req = bool(body.get("dmRequireMentions", trigger_mode == "keywords"))
            cfg = {
                "triggerMode": trigger_mode,
                "mentions": mentions,
                "selfName": self_name,
                "dmRequireMentions": dm_req,
                "updatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            }
            save_runtime_rules(cfg)
            # Also sync .wecom_config.json if present
            try:
                old_cfg = json.loads(CONFIG_FILE.read_text(encoding="utf-8")) if CONFIG_FILE.exists() else {}
                old_cfg["mentions"] = mentions
                old_cfg["selfName"] = self_name
                CONFIG_FILE.write_text(json.dumps(old_cfg, ensure_ascii=False, indent=2), encoding="utf-8")
            except Exception:
                pass
            self.send_json({"ok": True, "runtimeRules": cfg})
            return

        if path == "/api/switch-group":
            group = str(body.get("group") or "").strip()
            if not group:
                self.send_json({"ok": False, "error": "群名不能为空"}, 400)
                return
            data, code = run_bridge(["switch-group", "--group", group], timeout=10)
            with _cache_lock:
                _doctor_cache["ts"] = 0.0
                _doctor_cache["data"] = None
            self.send_json(data, 200 if code == 0 else 400)
            return

        if path == "/api/send":
            group = str(body.get("group") or "").strip()
            text = str(body.get("text") or "").strip()
            webhook = str(body.get("webhook") or "").strip()
            if not text:
                self.send_json({"ok": False, "error": "消息内容不能为空"}, 400)
                return
            args = ["send", "--text", text]
            if group:
                args += ["--group", group]
            if webhook:
                args += ["--webhook", webhook]
            data, code = run_bridge(args, timeout=15)
            self.send_json(data, 200 if code == 0 else 500)
            return

        if path == "/api/rules":
            rules = body.get("rules")
            if isinstance(rules, list):
                save_rules(rules)
                self.send_json({"ok": True, "savedRules": rules})
            else:
                self.send_json({"ok": False, "error": "Invalid rules list"}, 400)
            return

        self.send_error(404, "Not Found")


def cleanup_pid(*_args):
    try:
        if PID_FILE.exists():
            info = json.loads(PID_FILE.read_text(encoding="utf-8"))
            if info.get("pid") == os.getpid():
                PID_FILE.unlink(missing_ok=True)
    except Exception:
        pass
    sys.exit(0)


def main():
    port = int(os.environ.get("WECOM_CONSOLE_PORT", "0") or "0")
    if port <= 0:
        port = find_free_port(18765)

    server = ThreadingHTTPServer(("127.0.0.1", port), ConsoleHandler)
    url = f"http://127.0.0.1:{port}"
    PID_FILE.write_text(
        json.dumps({"pid": os.getpid(), "port": port, "url": url}, ensure_ascii=False),
        encoding="utf-8",
    )

    signal.signal(signal.SIGTERM, cleanup_pid)
    signal.signal(signal.SIGINT, cleanup_pid)

    print(json.dumps({"ok": True, "url": url, "pid": os.getpid()}, ensure_ascii=False), flush=True)
    try:
        server.serve_forever()
    finally:
        cleanup_pid()


if __name__ == "__main__":
    main()
