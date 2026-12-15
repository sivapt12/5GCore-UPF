# HPA for DPDK poll-mode apps: kind PoC

Runnable without SR-IOV hardware. The design, the production manifests and
how the PoC maps to them are in [`docs/hpa-sriov-scaling.md`](../../docs/hpa-sriov-scaling.md).
The production reference manifests are in `core-upg-vpp/manifests/hpa-sriov/`
and are not used by this PoC.

Scaling rule (same as production): scale out when the CPU utilisation of ANY
pod is above 60%, scale in only when C0 is below 1% on EVERY worker vCPU of EVERY pod,
and hold in between. The CPU utilisation is the per-worker-thread busy fraction, not
cgroup CPU, which a polling PMD pins at its limit. Both thresholds live only in
`monitoring/prometheus-values.yaml`.

```bash
make demo                       # kind cluster + Prometheus/Adapter + part 1 + part 2
SCALE_DOWN_WINDOW=60 make demo  # shorter scale-in wait
make validate                   # kubeconform/helm/promtool/dry-run checks (PoC + production)
make clean
```

| Path | What |
|---|---|
| `app/cmd/pmd-app` | DPDK-like busy-poll app: phased init with readiness gating, sessions, drain API, per-worker busy/CPU counters (C0), `RX_MODE=polling\|interrupt`, `WORK_PER_PACKET` |
| `app/cmd/trafficgen` | Load generator and steering layer: `--steer hash` (consistent hashing) or `--steer pin` (hot spot); existing sessions pinned; loss accounting |
| `images/testpmd` | Real `dpdk-testpmd` on a no-RX vdev (CPU-HPA anti-pattern) |
| `k8s/` | Namespace, testpmd + cgroup-CPU HPA, pmd-app + External-signal HPA, pmd-app-irq + Resource CPU HPA, trafficgen |
| `monitoring/` | Prometheus values (scaling recording rules and thresholds) and Prometheus Adapter values (external `pmd_scaling_signal`) |
| `tests/` | promtool unit tests for the scaling rules |
| `demo.sh` | End-to-end script; writes logs and `summary.env` to `evidence/run-*/` |
| `tools/plot_evidence.py` | Optional PNG chart from the exported Prometheus series |
| `evidence/` | Output of recorded runs |
