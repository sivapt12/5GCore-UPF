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
    t_out = float(m.get("scale_out_threshold", 60))
    t_in = float(m.get("scale_in_threshold", 1))
    fig, axes = plt.subplots(6, 1, figsize=(13, 19), sharex=True)
    panels = [
        ("cpu", "cgroup CPU (cores) per pod\npolling: flat at the limit\ninterrupt (irq): follows load", axes[0], None),
        ("util", "useful CPU utilisation %\nper pod (avg vCPU C0)", axes[1], (t_out, "scale-out: ANY pod > {:g}%")),
        ("c0max", "max per-vCPU C0 % per pod\n(log scale)", axes[2], (t_in, "scale-in: ALL vCPUs < {:g}%")),
        ("pps", "RX packets/s per pod", axes[3], None),
    ]
    for name, title, ax, thr in panels:
        for pod, (ts, vs) in sorted(load(run, name).items()):
            ax.plot(ts, vs, label=short(pod), linewidth=1.4)
        if thr:
            ax.axhline(thr[0], color="black", linestyle="--", linewidth=1, label=thr[1].format(thr[0]))
        ax.set_ylabel(title, fontsize=9)
        ax.grid(alpha=0.3)
        ax.legend(fontsize=7, ncol=4, loc="upper right")
    axes[2].set_yscale("symlog", linthresh=0.1)
    axes[2].set_ylim(bottom=0)

    ax = axes[4]
    for _, (ts, vs) in load(run, "signal").items():
        ax.step(ts, vs, where="post", color="tab:red", linewidth=1.8, label="pmd_scaling_signal (HPA External, target 1)")
    for _, (ts, vs) in load(run, "replicas").items():
        ax.step(ts, vs, where="post", color="tab:blue", linewidth=1.4, linestyle="--", label="HPA desired replicas")
    ax.set_ylabel("signal: >=1.15 out, 1 hold, 0 in\n/ desired replicas", fontsize=9)
    ax.grid(alpha=0.3)
    ax.legend(fontsize=8, loc="upper right")

    ax = axes[5]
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
        ("t_part2_start", "part 2: max/all CPU-util HPA"),
        ("t_hot_spot", "hot spot (1 pod)"),
        ("t_spread", "spread"),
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
        "HPA for DPDK poll-mode apps (kind PoC): part1 cgroup-CPU HPA replicas at idle={} | part2 idle={} "
        "hot-spot avg/max util={}/{}% -> max={} final={} lost={} rejected={}".format(
            m.get("part1_replicas_at_idle", "?"), m.get("part2_idle_replicas", "?"),
            m.get("hot_spot_avg_util", "?"), m.get("hot_spot_max_util", "?"),
            m.get("part2_max_replicas", "?"), m.get("part2_final_replicas", "?"),
            m.get("part2_lost_packets", "?"), m.get("part2_rejected_sessions", "?")),
        fontsize=10)
    fig.tight_layout()
    out = os.path.join(run, "hpa-dpdk-demo.png")
    fig.savefig(out, dpi=110)
    print(out)


if __name__ == "__main__":
    main()
