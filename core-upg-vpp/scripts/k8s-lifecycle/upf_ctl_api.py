#!/usr/bin/env python3
"""UPF control API served on the pod's eth0 (management network).

VPP/UPG-VPP has no HTTP control plane of its own, so this small stdlib
server fronts the local VPP CLI socket for Kubernetes and external tooling:

  GET  /healthz              liveness (VPP CLI answers)
  GET  /readyz               200 only if upf_ready.sh passes; 503 while draining
  GET  /status               JSON state
  GET  /metrics              upf_active_sessions, upf_draining, upf_ready,
                             per-worker busy/total clocks (useful CPU / C0
                             fallback), rx-mode, N3 kernel tap/macvlan
                             counters, ConnectX-7 VF ethtool + RDMA counters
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
import ssl
import subprocess
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

RUN_DIR = os.environ.get("UPF_RUN_DIR", "/run/vpp")
SYSFS_ROOT = os.environ.get("UPF_SYSFS_ROOT", "/sys")
POD_ID = os.environ.get("UPF_POD_ID", "")
POD_NAME = os.environ.get("POD_NAME", "")
POD_NAMESPACE = os.environ.get("POD_NAMESPACE", "")
SOCK = os.environ.get("UPF_CLI_SOCK", f"{RUN_DIR}/cli{POD_ID}.sock")
LC_DIR = os.path.dirname(os.path.abspath(__file__))
HOOK_DIR = os.environ.get("UPF_DRAIN_HOOK_DIR", f"{LC_DIR}/drain.d")
PORT = int(os.environ.get("UPF_CTL_PORT", "8080"))
SESSION_RE = re.compile(os.environ.get("UPF_SESSION_REGEX", r"CP F-SEID"))
DRAIN_TIMEOUT = int(os.environ.get("UPF_DRAIN_TIMEOUT", "600"))
STATS_SOCK = os.environ.get("UPF_STATS_SOCK", f"{RUN_DIR}/stats.sock")
RX_MODE = os.environ.get("UPF_RX_MODE", "polling")
PMD_MGMT = os.environ.get("UPF_PMD_MGMT", "off").lower() in ("on", "enable", "yes", "true")
# Polling input nodes: their clocks on empty polls are the idle part of a
# worker's loop. Everything else a worker runs is packet work.
INPUT_NODES = set(os.environ.get("UPF_POLL_INPUT_NODES", "dpdk-input,virtio-input,memif-input,session-queue").split(","))
N3_KERNEL_IFS = os.environ.get("UPF_N3_KERNEL_IFS", "n3-net,vpp-n3").split(",")
VF_ETHTOOL_RE = re.compile(os.environ.get(
    "UPF_VF_ETHTOOL_REGEX",
    r"^((rx|tx)_vport_(unicast|multicast|broadcast)_(packets|bytes)|rx_out_of_buffer|rx_wqe_err|tx_queue_dropped)$"))
SAMPLE_EVERY = float(os.environ.get("UPF_METRICS_SAMPLE_SECONDS", "5"))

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
    patch_pod_deletion_cost(-1000)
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


RUNTIME_HDR = re.compile(r"^Thread (\d+) (\S+) \(lcore (\d+)\)")
_metrics = {"text": "", "busy_source": "none", "ready": False, "deletion_cost": None}
_papi = {"stats": None}
_last_patched_cost = {"value": None, "disabled": False}


def patch_pod_deletion_cost(cost):
    """Set controller.kubernetes.io/pod-deletion-cost so ReplicaSet scale-in
    preferentially selects the pod with the fewest active PFCP sessions."""
    if _last_patched_cost["disabled"] or not (POD_NAME and POD_NAMESPACE):
        return
    if _last_patched_cost["value"] == cost:
        return
    host = os.environ.get("KUBERNETES_SERVICE_HOST")
    port = os.environ.get("KUBERNETES_SERVICE_PORT")
    tok_path = "/var/run/secrets/kubernetes.io/serviceaccount/token"
    ca_path = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
    if not (host and port and os.path.exists(tok_path)):
        _last_patched_cost["disabled"] = True
        return
    try:
        tok = open(tok_path).read().strip()
        ctx = ssl.create_default_context(cafile=ca_path)
        url = f"https://{host}:{port}/api/v1/namespaces/{POD_NAMESPACE}/pods/{POD_NAME}"
        payload = json.dumps({
            "metadata": {"annotations": {"controller.kubernetes.io/pod-deletion-cost": str(cost)}}
        }).encode()
        req = urllib.request.Request(
            url,
            data=payload,
            method="PATCH",
            headers={
                "Authorization": f"Bearer {tok}",
                "Content-Type": "application/strategic-merge-patch+json",
            },
        )
        with urllib.request.urlopen(req, context=ctx, timeout=5):
            pass
        _last_patched_cost["value"] = cost
    except urllib.error.HTTPError as e:
        if e.code in (401, 403):
            log(f"pod-deletion-cost patch disabled (HTTP {e.code}; grant pods patch RBAC to enable)")
            _last_patched_cost["disabled"] = True
    except Exception:
        pass


def worker_clocks_papi():
    """{thread: (name, lcore, busy_clocks, total_clocks)} from the stats segment
    (/sys/node/clocks needs statseg { per-node-counters on })."""
    from vpp_papi.vpp_stats import VPPStats  # noqa: needs VPP's python API in the image
    if _papi["stats"] is None:
        st = VPPStats(socketname=STATS_SOCK)
        st.connect()
        _papi["stats"] = st
    st = _papi["stats"]
    names = st["/sys/node/names"]
    clocks = st["/sys/node/clocks"]
    lcores = _papi.setdefault("lcores", thread_lcores())
    out = {}
    for t, per_node in enumerate(clocks):
        if t == 0 or t not in lcores:
            continue
        total = busy = 0
        for i, c in enumerate(per_node):
            total += c
            if names[i] not in INPUT_NODES:
                busy += c
        out[t] = (lcores[t][0], lcores[t][1], busy, total)
    return out


def thread_lcores():
    rc, out = vppctl("show", "runtime", timeout=10)
    res = {}
    for line in out.splitlines():
        m = RUNTIME_HDR.match(line)
        if m:
            res[int(m.group(1))] = (m.group(2), m.group(3))
    return res


def worker_clocks_cli():
    """Fallback: rebuild cumulative clocks from `show runtime` (Clocks column
    is clocks per vector, or per call when the node saw no vectors)."""
    rc, out = vppctl("show", "runtime", timeout=10)
    if rc != 0:
        return {}
    res, cur = {}, None
    for line in out.splitlines():
        m = RUNTIME_HDR.match(line)
        if m:
            t = int(m.group(1))
            cur = None if t == 0 else t
            if cur is not None:
                res[cur] = [m.group(2), m.group(3), 0.0, 0.0]
            continue
        f = line.split()
        if cur is None or len(f) < 7 or not f[2].isdigit():
            continue
        try:
            calls, vectors, clk = int(f[2]), int(f[3]), float(f[5])
        except ValueError:
            continue
        total = clk * (vectors if vectors else calls)
        res[cur][3] += total
        if f[0] not in INPUT_NODES:
            res[cur][2] += total
    return {t: tuple(v) for t, v in res.items()}


def read_int(path):
    try:
        with open(path) as f:
            return int(f.read().strip())
    except (OSError, ValueError):
        return None


def kernel_if_lines():
    out = []
    for ifc in N3_KERNEL_IFS:
        for stat, metric, direction in (("rx_packets", "packets", "rx"), ("tx_packets", "packets", "tx"),
                                        ("rx_bytes", "bytes", "rx"), ("tx_bytes", "bytes", "tx"),
                                        ("rx_dropped", "dropped", "rx"), ("tx_dropped", "dropped", "tx")):
            v = read_int(f"/sys/class/net/{ifc}/statistics/{stat}")
            if v is not None:
                out.append(f'upf_n3_kernel_{metric}_total{{ifname="{ifc}",direction="{direction}"}} {v}')
    return out


def vf_lines():
    out = []
    for f in ("vf_n4", "vf_n6"):
        try:
            pci, ifname, rdma = open(f"{RUN_DIR}/{f}").read().split()
        except (OSError, ValueError):
            continue
        try:
            r = subprocess.run(["ethtool", "-S", ifname], capture_output=True, text=True, timeout=3)
            for line in r.stdout.splitlines():
                k, _, v = line.strip().partition(":")
                if VF_ETHTOOL_RE.match(k) and v.strip().isdigit():
                    out.append(f'upf_vf_ethtool_total{{ifname="{ifname}",stat="{k}"}} {v.strip()}')
        except (OSError, subprocess.TimeoutExpired):
            pass
        oob = read_int(f"{SYSFS_ROOT}/bus/pci/devices/{pci}/infiniband/{rdma}/ports/1/hw_counters/out_of_buffer")
        if oob is not None:
            out.append(f'upf_vf_rdma_out_of_buffer_total{{ifname="{ifname}",rdma="{rdma}"}} {oob}')
    return out


def sampler():
    while True:
        lines = []
        workers, source = {}, "none"
        try:
            workers, source = worker_clocks_papi(), "vpp_papi"
        except Exception:  # noqa: vpp_papi missing or stats socket not up yet
            _papi["stats"] = None
            workers = worker_clocks_cli()
            source = "show_runtime" if workers else "none"
        lines.append("# TYPE upf_worker_clocks_total counter")
        lines.append("# TYPE upf_worker_busy_clocks_total counter")
        for _, (name, lcore, busy, total) in sorted(workers.items()):
            lines.append(f'upf_worker_clocks_total{{thread="{name}",cpu="{lcore}"}} {total:.0f}')
            lines.append(f'upf_worker_busy_clocks_total{{thread="{name}",cpu="{lcore}"}} {busy:.0f}')
        lines.append(f'upf_busy_metrics_source{{source="{source}"}} 1')
        polling = RX_MODE == "polling"
        lines.append(f"upf_rx_mode_polling {int(polling)}")
        lines.append(f"upf_pmd_mgmt_monitor {int(PMD_MGMT)}")
        # Hardware C0 of the pinned cores only reflects load when idle
        # workers actually leave C0: interrupt/adaptive rx-mode, or polling
        # with pmd-mgmt monitor (MWAITX). A plain polling PMD is always C0.
        lines.append(f"upf_c0_hw_valid {int((not polling) or PMD_MGMT)}")
        is_ready, _ = ready()
        sessions = max(active_sessions(0), 0)
        cost = -1000 if draining() else sessions
        patch_pod_deletion_cost(cost)
        lines.append("# TYPE upf_pod_deletion_cost gauge")
        lines.append(f"upf_pod_deletion_cost {cost}")
        lines += kernel_if_lines()
        lines += vf_lines()
        _metrics.update(text="\n".join(lines) + "\n", busy_source=source, ready=is_ready, deletion_cost=cost)
        time.sleep(SAMPLE_EVERY)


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
            ok = _metrics["ready"] and not draining()
            body = (
                "# TYPE upf_active_sessions gauge\n"
                f"upf_active_sessions {max(active_sessions(), 0)}\n"
                "# TYPE upf_draining gauge\n"
                f"upf_draining {int(draining())}\n"
                "# TYPE upf_ready gauge\n"
                f"upf_ready {int(ok)}\n"
            ) + _metrics["text"]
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
    log(f"listening on :{PORT} (cli socket {SOCK}, rx_mode {RX_MODE}, pmd_mgmt {PMD_MGMT})")
    threading.Thread(target=sampler, daemon=True).start()
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
