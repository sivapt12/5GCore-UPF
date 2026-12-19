#!/usr/bin/env python3
"""SMF + gNB simulator for validating the core-upg-vpp Kubernetes HPA stack.

Discovers Ready upf-hpa replicas via Kubernetes EndpointSlices, manages
PFCP sessions over UDP :8805, sends GTP-U traffic over UDP :2152, and
gracefully drains/releases sessions on pods that leave Ready EndpointSlices
(preStop drain).
"""
import json
import os
import socket
import ssl
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NAMESPACE = os.environ.get("UPF_NAMESPACE", "upf")
SERVICE = os.environ.get("UPF_SERVICE", "upf-hpa")
PORT = int(os.environ.get("SIM_PORT", "8090"))
DRAIN_RELEASE_SECONDS = float(os.environ.get("DRAIN_RELEASE_SECONDS", "6"))


def log(msg):
    print(time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime()), "smf-gnb-sim:", msg, flush=True)


class Sim:
    def __init__(self):
        self.lock = threading.Lock()
        self.mode = "idle"
        self.target_sessions = 0
        self.pps_per_session = 0.0
        self.ready_pods = []  # [(pod_name, ip)]
        self.first_seen = {}  # pod_name -> ts
        self.sessions = {}    # seid -> {"pod": name, "ip": ip, "draining_since": None|ts}
        self.seid_seq = 1
        self.stats = {
            "sessions_created": 0,
            "sessions_released": 0,
            "packets_sent": 0,
            "packets_acked": 0,
            "packets_lost": 0,
            "draining_pods_seen": 0,
        }
        self.pfcp_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.pfcp_sock.settimeout(1.0)
        self.gtpu_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.gtpu_sock.settimeout(0.2)

    def _discover_ready_pods(self):
        host = os.environ["KUBERNETES_SERVICE_HOST"]
        port = os.environ["KUBERNETES_SERVICE_PORT"]
        tok = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
        ctx = ssl.create_default_context(cafile="/var/run/secrets/kubernetes.io/serviceaccount/ca.crt")
        url = (
            f"https://{host}:{port}/apis/discovery.k8s.io/v1/namespaces/{NAMESPACE}/endpointslices"
            f"?labelSelector=kubernetes.io/service-name%3D{SERVICE}"
        )
        req = urllib.request.Request(url, headers={"Authorization": f"Bearer {tok}"})
        data = json.loads(urllib.request.urlopen(req, context=ctx, timeout=5).read())
        pods = []
        now = time.time()
        for sl in data.get("items", []):
            for ep in sl.get("endpoints", []):
                cond = ep.get("conditions", {})
                if not cond.get("ready", False):
                    continue
                addrs = ep.get("addresses", [])
                if not addrs:
                    continue
                name = (ep.get("targetRef") or {}).get("name") or addrs[0]
                self.first_seen.setdefault(name, now)
                pods.append((name, addrs[0]))
        pods.sort(key=lambda x: (self.first_seen.get(x[0], now), x[0]))
        return pods

    def _pfcp_send(self, ip, payload):
        try:
            self.pfcp_sock.sendto(json.dumps(payload).encode("utf-8"), (ip, 8805))
            self.pfcp_sock.recvfrom(1024)
            return True
        except OSError:
            return False

    def _create_session(self, pod_name, ip):
        seid = f"0x{self.seid_seq:08x}"
        self.seid_seq += 1
        if self._pfcp_send(ip, {"op": "create", "seid": seid}):
            self.sessions[seid] = {"pod": pod_name, "ip": ip, "draining_since": None}
            self.stats["sessions_created"] += 1
            return True
        return False

    def _delete_session(self, seid):
        sess = self.sessions.pop(seid, None)
        if not sess:
            return
        self._pfcp_send(sess["ip"], {"op": "delete", "seid": seid})
        self.stats["sessions_released"] += 1

    def reconcile_loop(self):
        while True:
            try:
                pods = self._discover_ready_pods()
            except Exception as e:
                log(f"endpoint discovery failed: {e}")
                time.sleep(2)
                continue

            ready_map = dict(pods)
            now = time.time()
            with self.lock:
                self.ready_pods = pods
                # Mark sessions whose pod left Ready EndpointSlices as draining,
                # and release them after DRAIN_RELEASE_SECONDS so preStop completes cleanly.
                to_release = []
                for seid, sess in list(self.sessions.items()):
                    if sess["pod"] not in ready_map:
                        if sess["draining_since"] is None:
                            sess["draining_since"] = now
                            self.stats["draining_pods_seen"] += 1
                            log(f"pod {sess['pod']} left Ready endpoints; draining session {seid}")
                        elif now - sess["draining_since"] >= DRAIN_RELEASE_SECONDS:
                            to_release.append(seid)
                for seid in to_release:
                    pod = self.sessions[seid]["pod"]
                    self._delete_session(seid)
                    log(f"released session {seid} from draining pod {pod}")

                # Adjust active sessions on Ready pods to match target_sessions and mode
                active_on_ready = [s for s, v in self.sessions.items() if v["draining_since"] is None]
                if not pods or self.target_sessions == 0:
                    for seid in active_on_ready:
                        self._delete_session(seid)
                else:
                    if self.mode == "hotspot":
                        hot_pod, hot_ip = pods[0]
                        # Remove sessions not on hot pod
                        for seid in list(active_on_ready):
                            if self.sessions[seid]["pod"] != hot_pod:
                                self._delete_session(seid)
                                active_on_ready.remove(seid)
                        while len(active_on_ready) > self.target_sessions:
                            seid = active_on_ready.pop()
                            self._delete_session(seid)
                        while len(active_on_ready) < self.target_sessions:
                            if self._create_session(hot_pod, hot_ip):
                                active_on_ready.append(f"0x{self.seid_seq - 1:08x}")
                            else:
                                break
                    else:
                        # spread or drop: distribute sessions across Ready pods
                        while len(active_on_ready) > self.target_sessions:
                            seid = active_on_ready.pop()
                            self._delete_session(seid)
                        # Count per ready pod
                        counts = {p[0]: 0 for p in pods}
                        for seid in active_on_ready:
                            p = self.sessions[seid]["pod"]
                            if p in counts:
                                counts[p] += 1
                        while len(active_on_ready) < self.target_sessions:
                            pod_name, ip = min(pods, key=lambda x: counts[x[0]])
                            if self._create_session(pod_name, ip):
                                counts[pod_name] += 1
                                active_on_ready.append(f"0x{self.seid_seq - 1:08x}")
                            else:
                                break
            time.sleep(2.0)

    def traffic_loop(self):
        tick = 0.1
        accum = 0.0
        while True:
            t0 = time.monotonic()
            with self.lock:
                pps = self.pps_per_session
                items = list(self.sessions.items())
            if pps > 0 and items:
                accum += pps * tick
                pkts_per_sess = int(accum)
                if pkts_per_sess >= 1:
                    accum -= pkts_per_sess
                    for seid, sess in items:
                        msg = json.dumps({"seid": seid, "pkts": pkts_per_sess, "ack": True}).encode("utf-8")
                        try:
                            self.gtpu_sock.sendto(msg, (sess["ip"], 2152))
                            self.gtpu_sock.recvfrom(256)
                            with self.lock:
                                self.stats["packets_sent"] += pkts_per_sess
                                self.stats["packets_acked"] += pkts_per_sess
                        except OSError:
                            with self.lock:
                                self.stats["packets_sent"] += pkts_per_sess
                                self.stats["packets_lost"] += pkts_per_sess
            else:
                accum = 0.0
            elapsed = time.monotonic() - t0
            time.sleep(max(0.01, tick - elapsed))

    def set_load(self, mode, sessions, pps_per_session):
        with self.lock:
            old_mode = self.mode
            self.mode = mode
            self.target_sessions = int(sessions)
            self.pps_per_session = float(pps_per_session)
            # When switching from hotspot to spread/drop, reset active sessions so they rebalance cleanly
            if old_mode != mode and mode in ("spread", "drop", "idle"):
                for seid in [s for s, v in self.sessions.items() if v["draining_since"] is None]:
                    self._delete_session(seid)
        log(f"load updated: mode={mode} sessions={sessions} pps_per_session={pps_per_session}")

    def snapshot(self):
        with self.lock:
            per_pod = {}
            for s in self.sessions.values():
                per_pod[s["pod"]] = per_pod.get(s["pod"], 0) + 1
            return {
                "mode": self.mode,
                "target_sessions": self.target_sessions,
                "pps_per_session": self.pps_per_session,
                "ready_pods": [p[0] for p in self.ready_pods],
                "active_sessions": len(self.sessions),
                "sessions_per_pod": per_pod,
                **self.stats,
            }


def main():
    sim = Sim()
    threading.Thread(target=sim.reconcile_loop, daemon=True).start()
    threading.Thread(target=sim.traffic_loop, daemon=True).start()

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def _send(self, code, obj):
            data = (json.dumps(obj) + "\n").encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if self.path == "/stats":
                self._send(200, sim.snapshot())
            elif self.path == "/healthz":
                self._send(200, {"ok": True})
            else:
                self._send(404, {"error": "not found"})

        def do_POST(self):
            if self.path == "/load":
                n = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(n).decode("utf-8") or "{}")
                sim.set_load(
                    body.get("mode", "idle"),
                    body.get("sessions", 0),
                    body.get("pps_per_session", 0),
                )
                self._send(200, sim.snapshot())
            else:
                self._send(404, {"error": "not found"})

    log(f"listening on :{PORT} (namespace={NAMESPACE}, service={SERVICE})")
    ThreadingHTTPServer(("0.0.0.0", PORT), H).serve_forever()


if __name__ == "__main__":
    main()
