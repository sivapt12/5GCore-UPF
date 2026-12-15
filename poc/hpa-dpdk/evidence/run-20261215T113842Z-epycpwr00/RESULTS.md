# DPDK HPA proof on the epycpwr cluster (context kubernetes-admin@kubernetes, Kubernetes v1.34.13)

Run from epycpwr00 with `./demo.sh all` (commit 1ac2083 + `WORKLOAD_NODE` pinning), namespace `hpa-poc`, workloads pinned to node
epycpwr03 (emulated `poc.dpdk.io/vf` pool of 4 there), images imported into its containerd. Thresholds 60 (out) and 1 (in).

| Phase | Result |
|---|---|
| Part 1: testpmd, Resource CPU HPA, 0 PPS | 1 -> 4 replicas, CPU 100%/70%, RX-packets 0, Rx-pps 0 (anti-pattern) |
| 2b idle, polling pmd-app | cgroup CPU 1001m / 1000m per pod; useful util 0.00%, C0 0.00%; held at minReplicas 2 |
| 2b idle, interrupt-mode pmd-app-irq (Resource CPU HPA 60%) | 2m cgroup CPU, 0%/60%, stays at 1 |
| 2c hot spot (60 sessions x 60 pps pinned to one pod) | first scale-out after 44s: avg util 38.25% (<60), max 76.49% (>60); 2 -> 3 -> 4 (88s) |
| 2d spread (hash steering) | replicas 4 -> 4 over 120s, no flapping |
| 2e load drop (4 sessions x 1 pps) | C0 < 1% on every vCPU of every pod after 76s (max 0.75%, avg util 0.15%, max util 0.37%) |
| scale-in | first decision 303s after C0 < 1% (300s window), 4 -> 3 -> 2, 351s total; 2 pods drained (3.7s, ~30s), closed_forced=0 |
| Packet loss | trafficgen sent 835196, acked 835196, lost 0, rejected sessions 0, forced closes 0 |

Verdict printed by the demo: PART 2 RESULT: PASS. The deployment was left running (pmd-app 2, pmd-app-irq 1, trafficgen 1, Prometheus
and Adapter in `monitoring`, metrics-server in `kube-system`). See `demo.log`, `summary.env`, `hpa-timeline.log`, `pods/`, `prom/`.
