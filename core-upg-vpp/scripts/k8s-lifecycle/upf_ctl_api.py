#!/usr/bin/env python3
"""UPF control API served on the pod's eth0 (management network).

VPP/UPG-VPP has no HTTP control plane of its own, so this small stdlib
server fronts the local VPP CLI socket for Kubernetes and external tooling:

  GET  /healthz              liveness (VPP CLI answers)
  GET  /readyz               200 only if upf_ready.sh passes; 503 while draining
  GET  /status               JSON state
  GET  /metrics              upf_active_sessions, upf_draining, upf_ready
  POST /drain[?wait=true&timeout=600]
                             enter drain mode: readiness -> 503, run the
                             upstream deregistration hooks (drain.d/*), then
                             optionally block until PFCP sessions reach 0
  POST /undrain              leave drain mode (operator rollback)
"""
import glob
import json
import os
import re
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

RUN_DIR = os.environ.get("UPF_RUN_DIR", "/run/vpp")
POD_ID = os.environ.get("UPF_POD_ID", "")
SOCK = os.environ.get("UPF_CLI_SOCK", f"{RUN_DIR}/cli{POD_ID}.sock")
LC_DIR = os.path.dirname(os.path.abspath(__file__))
HOOK_DIR = os.environ.get("UPF_DRAIN_HOOK_DIR", f"{LC_DIR}/drain.d")
PORT = int(os.environ.get("UPF_CTL_PORT", "8080"))
SESSION_RE = re.compile(os.environ.get("UPF_SESSION_REGEX", r"CP F-SEID"))
DRAIN_TIMEOUT = int(os.environ.get("UPF_DRAIN_TIMEOUT", "600"))

_cache = {"t": 0.0, "sessions": -1}
_lock = threading.Lock()


def log(msg):
    print(time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime()), "upf-ctl:", msg, flush=True)


def vppctl(*args, timeout=3):
    try:
        out = subprocess.run(["vppctl", "-s", SOCK, *args], capture_output=True, text=True, timeout=timeout)
        return out.returncode, out.stdout
    except (subprocess.TimeoutExpired, FileNotFoundError):
        return 1, ""


def active_sessions(max_age=5.0):
    with _lock:
        if time.time() - _cache["t"] < max_age:
            return _cache["sessions"]
    rc, out = vppctl("show", "upf", "session", timeout=10)
    n = sum(1 for line in out.splitlines() if SESSION_RE.search(line)) if rc == 0 else -1
    with _lock:
        _cache.update(t=time.time(), sessions=n)
    return n


def draining():
    return os.path.exists(f"{RUN_DIR}/draining")


def ready():
    try:
        r = subprocess.run([f"{LC_DIR}/upf_ready.sh"], capture_output=True, text=True, timeout=15)
        return r.returncode == 0, r.stdout.strip()
    except subprocess.TimeoutExpired:
        return False, "readiness check timed out"


def run_hooks(phase):
    for hook in sorted(glob.glob(f"{HOOK_DIR}/*")):
        if not os.access(hook, os.X_OK):
            continue
        r = subprocess.run([hook, phase], capture_output=True, text=True, timeout=60)
        log(f"hook {os.path.basename(hook)} {phase}: rc={r.returncode} {r.stdout.strip()} {r.stderr.strip()}")


def start_drain():
    if draining():
        return False
    open(f"{RUN_DIR}/draining", "w").close()
    log(f"DRAIN: entering drain mode, active_sessions={active_sessions(0)}")
    run_hooks("drain")
    return True


def wait_drained(timeout):
    end = time.time() + timeout
    while time.time() < end:
        n = active_sessions(0)
        if n == 0:
            log("DRAIN: complete, no PFCP sessions left")
            open(f"{RUN_DIR}/drained", "w").close()
            return True
        log(f"DRAIN: waiting, active_sessions={n}")
        time.sleep(5)
    log(f"DRAIN: timeout after {timeout}s, active_sessions={active_sessions(0)}")
    return False


class Handler(BaseHTTPRequestHandler):
    def _send(self, code, body, ctype="application/json"):
        data = body if isinstance(body, bytes) else (json.dumps(body) + "\n").encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass

    def status(self):
        ok, why = ready()
        return {"ready": ok, "reason": why, "draining": draining(), "active_sessions": active_sessions()}

    def do_GET(self):
        path = urlparse(self.path).path
        if path == "/healthz":
            rc, _ = vppctl("show", "version")
            self._send(200 if rc == 0 else 503, {"vpp": rc == 0})
        elif path == "/readyz":
            ok, why = ready()
            self._send(200 if ok else 503, {"ready": ok, "reason": why})
        elif path == "/status":
            self._send(200, self.status())
        elif path == "/metrics":
            ok, _ = ready()
            body = (
                "# TYPE upf_active_sessions gauge\n"
                f"upf_active_sessions {max(active_sessions(), 0)}\n"
                "# TYPE upf_draining gauge\n"
                f"upf_draining {int(draining())}\n"
                "# TYPE upf_ready gauge\n"
                f"upf_ready {int(ok)}\n"
            )
            self._send(200, body.encode(), "text/plain; version=0.0.4")
        else:
            self._send(404, {"error": "not found"})

    def do_POST(self):
        u = urlparse(self.path)
        q = parse_qs(u.query)
        if u.path == "/drain":
            start_drain()
            if q.get("wait", ["false"])[0] == "true":
                timeout = int(q.get("timeout", [DRAIN_TIMEOUT])[0])
                ok = wait_drained(timeout)
                self._send(200 if ok else 504, self.status())
            else:
                self._send(202, self.status())
        elif u.path == "/undrain":
            if draining():
                os.remove(f"{RUN_DIR}/draining")
                run_hooks("undrain")
                log("DRAIN: cancelled")
            self._send(200, self.status())
        else:
            self._send(404, {"error": "not found"})


if __name__ == "__main__":
    log(f"listening on :{PORT} (cli socket {SOCK})")
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
