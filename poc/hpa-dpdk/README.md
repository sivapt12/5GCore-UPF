# HPA for DPDK poll-mode apps: kind PoC

Runnable without SR-IOV hardware. The design, the production manifests and
how the PoC maps to them are in [`docs/hpa-sriov-scaling.md`](../../docs/hpa-sriov-scaling.md).
The production reference manifests are in `core-upg-vpp/manifests/hpa-sriov/`
and are not used by this PoC.

```bash
make demo                       # kind cluster + Prometheus/Adapter + part 1 + part 2
SCALE_DOWN_WINDOW=60 make demo  # shorter scale-in wait
make validate                   # kubeconform/helm/dry-run checks (PoC + production)
make clean
```

| Path | What |
|---|---|
| `app/cmd/pmd-app` | DPDK-like busy-poll app: phased init with readiness gating, sessions, drain API, metrics |
| `app/cmd/trafficgen` | Load generator and steering layer (consistent hashing of new sessions, existing sessions pinned, loss accounting) |
| `images/testpmd` | Real `dpdk-testpmd` on a no-RX vdev (CPU-HPA anti-pattern) |
| `k8s/` | Namespace, testpmd + CPU HPA, pmd-app + custom-metric HPA, trafficgen |
| `monitoring/` | Prometheus and Prometheus Adapter Helm values |
| `demo.sh` | End-to-end script; writes logs and `summary.env` to `evidence/run-*/` |
| `tools/plot_evidence.py` | Optional PNG chart from the exported Prometheus series |
| `evidence/` | Output of a recorded run |
