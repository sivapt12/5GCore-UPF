#!/usr/bin/env python3
"""Render a demo run's Prometheus series (written by demo.sh) as one PNG.

usage: plot_evidence.py <run-dir>     (needs matplotlib)
"""
import json
import os
import sys
from datetime import datetime, timezone

import matplotlib

matplotlib.use("Agg")
import matplotlib.dates as mdates  # noqa: E402
import matplotlib.pyplot as plt  # noqa: E402


def load(run, name):
    try:
        with open(os.path.join(run, "prom", name + ".json")) as f:
            res = json.load(f)["data"]["result"]
    except (OSError, KeyError, ValueError):
        return {}
    out = {}
    for s in res:
        label = s["metric"].get("pod", name)
        out[label] = (
            [datetime.fromtimestamp(float(t), timezone.utc) for t, _ in s["values"]],
            [float(v) for _, v in s["values"]],
        )
    return out


def marks(run):
    m = {}
    with open(os.path.join(run, "summary.env")) as f:
        for line in f:
            k, _, v = line.strip().partition("=")
            if k.startswith("t_"):
                m[k] = datetime.fromtimestamp(int(v), timezone.utc)
            else:
                m[k] = v
    return m


def short(pod):
    parts = pod.split("-")
    return f"{parts[0]}-{parts[-1]}" if len(parts) > 2 else pod


def main():
    run = sys.argv[1]
    m = marks(run)
    fig, axes = plt.subplots(4, 1, figsize=(13, 13), sharex=True)
    panels = [
        ("cpu", "CPU (cores) per pod\nflat at the 0.5-core limit, load or no load", axes[0]),
        ("pps", "RX packets/s per pod", axes[1]),
        ("sessions", "active sessions per pod", axes[2]),
    ]
    for name, title, ax in panels:
        for pod, (ts, vs) in sorted(load(run, name).items()):
            ax.plot(ts, vs, label=short(pod), linewidth=1.4)
        ax.set_ylabel(title, fontsize=9)
        ax.grid(alpha=0.3)
        ax.legend(fontsize=7, ncol=4, loc="upper right")

    ax = axes[3]
    for name, label, style in [("pods_testpmd", "testpmd pods (CPU HPA, 0 PPS)", "-."),
                               ("pods_ready", "ready pmd-app pods", "-"), ("pods_draining", "draining pmd-app pods", "--")]:
        for _, (ts, vs) in load(run, name).items():
            ax.step(ts, vs, style, where="post", label=label, linewidth=1.8)
    ax.set_ylabel("pods", fontsize=9)
    ax.grid(alpha=0.3)
    ax2 = ax.twinx()
    for name, label, color in [("lost", "packets lost (generator)", "red"), ("rejected", "sessions rejected", "purple")]:
        for _, (ts, vs) in load(run, name).items():
            ax2.plot(ts, vs, color=color, linestyle=":", linewidth=2, label=label)
    ax2.set_ylim(-0.5, 10)
    ax2.set_ylabel("lost / rejected", fontsize=9)
    h1, l1 = ax.get_legend_handles_labels()
    h2, l2 = ax2.get_legend_handles_labels()
    ax.legend(h1 + h2, l1 + l2, fontsize=8, loc="upper right")

    events = [
        ("t_part1_start", "part 1: CPU HPA on testpmd (0 PPS)"),
        ("t_part2_start", "part 2: custom-metric HPA"),
        ("t_load_on", "load on"),
        ("t_load_drop", "load drop"),
    ]
    for i, (key, text) in enumerate(events):
        if key in m:
            for a in axes:
                a.axvline(m[key], color="grey", linestyle="--", linewidth=0.8)
            axes[0].annotate(text, (m[key], axes[0].get_ylim()[1]), fontsize=8, rotation=0,
                             xytext=(3, -12 - 11 * (i % 2)), textcoords="offset points")
    axes[-1].xaxis.set_major_formatter(mdates.DateFormatter("%H:%M", tz=timezone.utc))
    axes[-1].set_xlabel("time (UTC)")
    fig.suptitle(
        "HPA for DPDK poll-mode apps (kind PoC): part1 CPU-HPA replicas at idle={} | part2 max={} final={} lost={} rejected={}".format(
            m.get("part1_replicas_at_idle", "?"), m.get("part2_max_replicas", "?"), m.get("part2_final_replicas", "?"),
            m.get("part2_lost_packets", "?"), m.get("part2_rejected_sessions", "?")),
        fontsize=10)
    fig.tight_layout()
    out = os.path.join(run, "hpa-dpdk-demo.png")
    fig.savefig(out, dpi=110)
    print(out)


if __name__ == "__main__":
    main()
