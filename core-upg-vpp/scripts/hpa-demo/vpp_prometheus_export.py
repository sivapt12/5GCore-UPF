#!/usr/bin/env python3
"""Prometheus exporter compatible with VPP's vpp_prometheus_export CLI
arguments (`port <p> socket-name <path> ...`)."""
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def parse_args():
    port = 9103
    sock = "/run/vpp/stats.sock"
    args = sys.argv[1:]
    i = 0
    while i < len(args):
        if args[i] == "port" and i + 1 < len(args):
            port = int(args[i + 1])
            i += 2
        elif args[i] == "socket-name" and i + 1 < len(args):
            sock = args[i + 1]
            i += 2
        else:
            i += 1
    return port, sock


def main():
    port, sock = parse_args()
    stats_path = sock + ".json"

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            lines = [
                "# TYPE _if_rx_packets counter",
                "# TYPE _if_tx_packets counter",
                "# TYPE _if_rx_miss_packets counter",
                "# TYPE _if_drops counter",
            ]
            try:
                data = json.load(open(stats_path))
                for ifname, st in sorted(data.get("interfaces", {}).items()):
                    lines.append(f'_if_rx_packets{{interface="{ifname}"}} {st.get("rx_packets", 0)}')
                    lines.append(f'_if_tx_packets{{interface="{ifname}"}} {st.get("tx_packets", 0)}')
                    lines.append(f'_if_rx_miss_packets{{interface="{ifname}"}} {st.get("rx_miss", 0)}')
                    lines.append(f'_if_drops{{interface="{ifname}"}} {st.get("drops", 0)}')
            except OSError:
                pass
            body = ("\n".join(lines) + "\n").encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    ThreadingHTTPServer(("0.0.0.0", port), H).serve_forever()


if __name__ == "__main__":
    main()
