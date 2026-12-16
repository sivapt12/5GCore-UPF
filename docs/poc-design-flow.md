# HPA for DPDK poll-mode apps: PoC design flow

This document explains how the PoC in [`poc/hpa-dpdk/`](https://github.com/sivapt12/5GCore-UPF/tree/main/poc/hpa-dpdk) works, end to end.
It is based on `main` of `sivapt12/5GCore-UPF` at `8ecc9d2`, after
[PR #1](https://github.com/sivapt12/5GCore-UPF/pull/1) and [PR #2](https://github.com/sivapt12/5GCore-UPF/pull/2) were merged. The numbers come from the epycpwr00 run on branch
[`cursor/hpa-dpdk-epycpwr-run-7083`](https://github.com/sivapt12/5GCore-UPF/tree/cursor/hpa-dpdk-epycpwr-run-7083/poc/hpa-dpdk/evidence/run-20261215T113842Z-epycpwr00).
The production design it mirrors is [`docs/hpa-sriov-scaling.md`](https://github.com/sivapt12/5GCore-UPF/blob/main/docs/hpa-sriov-scaling.md), with manifests in
[`core-upg-vpp/manifests/hpa-sriov/`](https://github.com/sivapt12/5GCore-UPF/tree/main/core-upg-vpp/manifests/hpa-sriov).

**In one paragraph.** A DPDK worker that polls its RX queue uses 100% of its CPU even at 0 packets/s, so a CPU HPA scales it out
while it is idle. The PoC measures *useful* CPU instead. For each worker thread (one vCPU), it records how much of the thread's CPU time
went to packet work. Prometheus turns that into a per-vCPU C0 percentage, then into one number, `pmd:scaling_signal`. The signal is
≥ 1.15 when **any** pod is above 60%, 0 when **every** vCPU of **every** pod is below 1%, and 1 otherwise. Prometheus Adapter
publishes it as an External metric, and an `autoscaling/v2` HPA with target `1` scales out, scales in, or holds. Pods only become Ready
after a phased start-up. Before they exit, they drain their sessions through a preStop hook. A steering layer only sends *new* sessions
to Ready pods. The epycpwr00 run scaled 2 → 4 → 2 with **835,196 packets sent and acked, 0 lost**.

---

## Contents

1. [Purpose and the problem](#1-purpose-and-the-problem)
2. [Architecture](#2-architecture)
3. [Metrics pipeline](#3-metrics-pipeline)
4. [HPA logic](#4-hpa-logic)
5. [Pod lifecycle](#5-pod-lifecycle)
6. [Demo walkthrough and epycpwr00 results](#6-demo-walkthrough-and-epycpwr00-results)
7. [How to run it](#7-how-to-run-it)
8. [Known limitations and differences from production](#8-known-limitations-and-differences-from-production)
9. [One scale-out and one scale-in, end to end](#9-one-scale-out-and-one-scale-in-end-to-end)

---

## 1. Purpose and the problem

### 1.1 Why poll-mode pins the CPU

A DPDK poll-mode driver (PMD) worker never blocks. It calls `rx_burst` on its queue in a tight loop, whether or not packets arrive.
Three consequences:

* **cgroup CPU is always at the limit.** The kernel sees a thread that is always runnable, so `container_cpu_usage_seconds_total`
  grows at the full CPU allocation at 0 PPS and at line rate alike.
* **The core never leaves C0.** Hardware C-state residency is also ~100%, unless the worker can sleep: VPP `rx-mode adaptive|interrupt`,
  or DPDK `pmd-mgmt monitor` (MWAITX) on the AMD-patched build.
* **Load is invisible in CPU numbers.** What changes with load is how much of each loop iteration does real work (receive, process,
  transmit) versus empty polls.

### 1.2 Why a plain CPU HPA fails

A `type: Resource` CPU HPA computes `desired = ceil(currentReplicas × currentUtilisation / target)`. For a polling pod, utilisation is
always 100% of its request. With a 70% target the ratio is 1.43, so every evaluation adds pods until `maxReplicas`, even with no
traffic. It also never scales in, because utilisation never drops.

The PoC proves this in **Part 1**. Real `dpdk-testpmd` runs on a `net_null` vdev with `no-rx=1`, so it receives nothing. Its CPU HPA
(target 70%) still scales it **1 → 4** while the port statistics show `RX-packets: 0`, `Rx-pps: 0` (section 6.2).

A second problem is aggregation. HPA `Pods` and `Resource` metrics are **averages across pods**. With one pod at 76% and one idle pod,
the average is 38%. An average-based HPA would not scale, even though the hot pod is close to dropping packets. The requirement is
max-across-pods for scale-out and all-vCPUs-of-all-pods for scale-in, and neither can be expressed as an average.

### 1.3 What the PoC demonstrates

| Claim | Where it is shown |
|---|---|
| A cgroup-CPU HPA scales a polling PMD at 0 PPS | Part 1 (testpmd) |
| Useful CPU (per-vCPU C0) is ~0 at idle, while cgroup CPU is at the limit | Part 2b |
| An interrupt-mode app works with a plain CPU HPA | Part 2b (`pmd-app-irq`) |
| One hot pod above 60% triggers scale-out even when the average is below 60% | Part 2c |
| Between 1% and 60% the HPA holds (no flapping) | Part 2d |
| C0 below 1% on every vCPU triggers scale-in after a 300 s window, one pod at a time | Part 2e |
| Scale-in drains sessions before the pod exits, with zero packet loss | Part 2e + evidence |

---

## 2. Architecture

### 2.1 Components

```mermaid
flowchart LR
  subgraph ns_poc["namespace hpa-poc"]
    TG["trafficgen<br/>steering layer + load generator<br/>:8081 ctl + metrics"]
    subgraph PMD["Deployment pmd-app (2..4)<br/>1 CPU, 1 x poc.dpdk.io/vf each"]
      P1["pmd-app pod<br/>2 polling workers<br/>:2152/udp data, :8080 ctl + metrics"]
      P2["pmd-app pod"]
    end
    IRQ["Deployment pmd-app-irq (1..2)<br/>interrupt-mode workers"]
    TPMD["Deployment testpmd (Part 1 only)<br/>dpdk-testpmd, net_null no-rx"]
    SVC["Service pmd-app<br/>(EndpointSlice only)"]
    HPA1["HPA pmd-app<br/>External pmd_scaling_signal, target 1"]
    HPA2["HPA pmd-app-irq-cpu<br/>Resource CPU 60%"]
    HPA0["HPA testpmd-cpu<br/>Resource CPU 70%"]
  end
  subgraph ns_mon["namespace monitoring"]
    PROM["Prometheus server<br/>scrape 5s, recording rules"]
    AD["Prometheus Adapter<br/>external + custom metrics APIs"]
  end
  MS["metrics-server<br/>metrics.k8s.io"]
  NODE["Node status<br/>poc.dpdk.io/vf = 4"]

  TG -- "UDP data, 1 ack per packet" --> P1
  TG -- "UDP data" --> P2
  TG -. "polls EndpointSlice every 1s" .-> SVC
  SVC -.-> P1
  SVC -.-> P2
  PROM -- "scrape /metrics" --> P1
  PROM -- "scrape" --> P2
  PROM -- "scrape" --> IRQ
  PROM -- "scrape" --> TG
  AD -- "PromQL" --> PROM
  HPA1 -- "external.metrics.k8s.io" --> AD
  HPA2 -- "metrics.k8s.io" --> MS
  HPA0 -- "metrics.k8s.io" --> MS
  HPA1 -- "scale" --> PMD
  HPA2 -- "scale" --> IRQ
  HPA0 -- "scale" --> TPMD
  NODE -. "finite VF pool limits pods" .-> PMD
```

| Component | Code / manifest | Role |
|---|---|---|
| **testpmd** (anti-pattern) | `images/testpmd/`, `k8s/cpu-hpa/testpmd-cpu-hpa.yaml` | Real `dpdk-testpmd` (Ubuntu 24.04, DPDK 23.11) with `--no-huge --no-pci --vdev=net_null0,no-rx=1 --forward-mode=rxonly`. A main lcore plus one forwarding lcore float over the container's cpuset. Request and limit are 500m. Its `Resource` CPU HPA (70%, 1..4) is the counter-example. |
| **pmd-app** (polling) | `app/cmd/pmd-app/main.go`, `k8s/pmd-app/pmd-app.yaml` | DPDK-like "UPF". `WORKERS=2` goroutines, each locked to an OS thread (`runtime.LockOSThread`), busy-poll non-blocking UDP sockets on port 2152. `SO_REUSEPORT` gives one socket per worker, standing in for RSS queues. `WORK_PER_PACKET=200us` spins on thread CPU time per packet to model GTP-U decap and PDR/FAR lookup. Each pod requests and is limited to 1 CPU and 1 `poc.dpdk.io/vf`. |
| **pmd-app-irq** (interrupt) | `k8s/pmd-app/pmd-app-irq.yaml` | Same binary with `RX_MODE=interrupt`: blocking `recv` with a 200 ms `SO_RCVTIMEO`, so cgroup CPU follows load. It requests 250m and has no VF request. Its HPA `pmd-app-irq-cpu` is a plain `Resource` CPU HPA, 60%, 1..2. It is not in the steering set (label `app=pmd-app-irq`), so it receives no traffic in the demo. |
| **trafficgen** | `app/cmd/trafficgen/main.go`, `k8s/trafficgen/trafficgen.yaml` | Two roles. (1) **Steering layer**, standing in for the SMF or BGP ECMP: it lists the `pmd-app` EndpointSlice every second, sends each *new* session to a Ready backend, and keeps each existing session pinned to its backend. (2) **Load generator**: N concurrent sessions at R pps each, lifetime 20–60 s, then a FIN. Every packet is acked, so `lost = sent − acked` per session. |
| **Control API / drain endpoint** | `pmd-app` `routes()` on `:8080` | `/healthz`, `/readyz` (503 while initialising or draining), `/status`, `POST /drain?wait=true&timeout=…`, `/metrics`. The same binary, run as `pmd-app drain --wait --timeout=120s`, is the preStop client. |
| **Metrics exporter** | `pmd-app` `/metrics`, trafficgen `/metrics` | Built into the apps (`internal/promtext`), with no sidecar. Per worker: `pmd_worker_cpu_seconds_total`, `pmd_worker_busy_seconds_total`, rx/tx/empty-poll counters. Per pod: `pmd_ready`, `pmd_draining`, `pmd_rx_mode_polling`, sessions, RX-queue depth and drops from `/proc/net/udp`. trafficgen exports `tg_*` sent/acked/lost/rejected. |
| **Prometheus** | `monitoring/prometheus-values.yaml` (chart `prometheus-community/prometheus` 31.2.0) | Server only, with a 5 s scrape and evaluation interval and no persistence. The chart's default `kubernetes-pods` job scrapes pods annotated `prometheus.io/scrape` and maps pod labels, so `app`, `namespace` and `pod` appear on every series. It holds the threshold and scaling recording rules. |
| **Prometheus Adapter** | `monitoring/prometheus-adapter-values.yaml` (chart 5.4.4) | Serves `external.metrics.k8s.io` (`pmd_scaling_signal`, plus diagnostics) and `custom.metrics.k8s.io` (per-pod utilisation, C0, PPS, sessions, queue depth, idle-poll ratio). Relist interval 15 s. |
| **metrics-server** | upstream v0.7.2, installed only if `metrics.k8s.io` is missing | Feeds the two `Resource` CPU HPAs and `kubectl top`. |
| **HPA objects** | `pmd-app` (External), `pmd-app-irq-cpu` (Resource), `testpmd-cpu` (Resource) | See section 4. |
| **Emulated VF pool** | `demo.sh advertise_vf_pool` | `kubectl patch node --subresource=status` adds extended resource `poc.dpdk.io/vf: 4` (`VF_POOL`) to one node (`VF_NODE`, or the first Ready, untainted worker). Each `pmd-app` pod requests 1, so at most 4 pods can be scheduled. That is why the HPA has `maxReplicas: 4`. |

The wire format (`app/internal/proto/proto.go`) is a 32-byte UDP datagram: magic `PMD1`, type (`DATA`=1, `FIN`=2, `ACK`=0x80 and
`REJECT`=0x40 flags), session ID, sequence number, and send timestamp. One datagram stands in for one GTP-U packet of a PDU session.

### 2.2 Mapping to production

| PoC | Production (`core-upg-vpp/manifests/hpa-sriov/`) |
|---|---|
| `pmd-app` worker threads polling UDP sockets on `eth0` | VPP workers polling **ConnectX-7 VFs** for **N4** (`mlx_vf_n4_dpdk`, PFCP) and **N6** (`mlx_vf_n6_dpdk`), mlx5 bifurcated PMD (`netdevice` + `isRdma`, no vfio-pci), plus **N3** over a **tap**: Multus macvlan `n3-net` on PF `ens6f0np0` → tc mirred → `vpp-n3` → VPP `tap3` |
| `SO_REUSEPORT` sockets ≈ RSS queues | One RX queue per worker on `n6`, one queue on `n4`, tapv2 queues for `tap3` |
| `WORK_PER_PACKET=200us` | Real GTP-U / PDR / FAR processing in UPG-VPP |
| Busy time ÷ thread CPU per worker | VPP busy-loop fraction (non-input node clocks ÷ all node clocks, `upf_worker_busy_clocks_total`) for plain polling, or **hardware C0** (MPERF/TSC, `upf-cstate-exporter`) when `upf_c0_hw_valid=1` (adaptive/interrupt rx-mode or `pmd-mgmt monitor`) |
| `pmd:*` recording rules, thresholds `hpa_poc:*` | Same structure as `upf:*` rules and `upf:*_threshold:percent` in `metrics/upf-scaling-rules.yaml` |
| External metric `pmd_scaling_signal`, target 1 | `upf_scaling_signal`, target 1 (`upf-hpa.yaml`); KEDA alternative in `alternatives/keda-scaledobject.yaml` |
| `pmd-app-irq` + `Resource` CPU HPA | `alternatives/upf-hpa-resource-cpu.yaml` (`ContainerResource`, valid only for adaptive/interrupt rx-mode) |
| `poc.dpdk.io/vf: 4` patched on the node | `SriovNetworkNodePolicy` with 8 VFs per PF, created ahead of time, so scale-out never waits for VF creation |
| Phases EAL → VF bind → mempool → workers gate `/readyz` | `upf_ready.sh`: VFs on `mlx5_core` with RDMA device, `n4`/`n6`/`tap3` up, N3 address on `tap3`, tc redirect present, buffers populated, workers running |
| preStop `pmd-app drain`, grace 150 s, drain timeout 120 s | preStop `upf_prestop_drain.sh` → `POST /drain?wait=true`, `drain.d` hooks withdraw new-session attraction (NRF, BGP), grace 720 s, `UPF_DRAIN_TIMEOUT=600` |
| trafficgen steering (rendezvous hash, pinned sessions) | The **SMF** selects a UPF replica for new PDU sessions. Each replica has its own N3/N4/N6 address (whereabouts) and advertises its N3 address as the F-TEID, so GTP-U goes straight to the owning replica |
| `pod-deletion-cost` = active sessions | Not set in production; the ReplicaSet picks the victim |
| min 2 / max 4; scaleUp 15 s, +1 pod/30 s; scaleDown 300 s, −1 pod/30 s | min 2 / max 14; scaleUp 60 s, +1 pod/60 s; scaleDown 300 s, −1 pod/300 s |

---

## 3. Metrics pipeline

```mermaid
flowchart TB
  subgraph POD["each pmd-app pod, per worker thread (queue label)"]
    W1["pmd_worker_busy_seconds_total<br/>thread CPU spent on packet work"]
    W2["pmd_worker_cpu_seconds_total<br/>thread on-CPU time (schedstat)"]
    W3["pmd_rx_mode_polling, pmd_draining, pmd_ready"]
  end
  W1 --> R1
  W2 --> R1
  W3 --> R1
  R1["pmd:vcpu_c0:percent<br/>per vCPU"] --> R2["pmd:pod_cpu_util:percent<br/>avg over the pod's vCPUs"]
  R1 --> R3["pmd:pod_c0_max_vcpu:percent<br/>max over the pod's vCPUs"]
  R2 --> R4["pmd:cpu_util_max_pod:percent<br/>max over non-draining pods"]
  R3 --> R5["pmd:c0_max_all_vcpus:percent<br/>max over all vCPUs of non-draining pods"]
  T1["hpa_poc:scale_out_cpu_util_threshold:percent = 60"] --> S
  T2["hpa_poc:scale_in_c0_threshold:percent = 1"] --> S
  R4 --> S["pmd:scaling_signal<br/>≥ 1.15 out / 0 in / 1 hold"]
  R5 --> S
  S --> AD["Prometheus Adapter external rule<br/>pmd_scaling_signal = max by namespace, app"]
  AD --> HPA["HPA pmd-app<br/>External, target Value 1"]
```

### 3.1 Per-vCPU counters in the app

Each worker thread is one "vCPU", the analogue of one pinned VPP worker core. `pmd-app` keeps two clocks per worker:

* **Busy time**, `pmd_worker_busy_seconds_total{queue}`. When `recvfrom` returns a packet, the worker reads its own thread CPU clock
  (`CLOCK_THREAD_CPUTIME_ID`). It then decodes the packet, spins until `WORK_PER_PACKET` of thread CPU has passed, updates the session
  table, and sends the ack. The elapsed thread CPU is added to `busyNs`. Empty polls are not counted as busy.
* **Thread CPU time**, `pmd_worker_cpu_seconds_total{queue}`. This is the first field of `/proc/self/task/<tid>/schedstat`, the total
  on-CPU nanoseconds of that worker's OS thread. It can be read from the scrape thread.

The app also exports `pmd_rx_mode_polling` (1 or 0) so the rules can choose the right formula, and `pmd_draining` so draining pods can be
excluded. The same formula is in `vcpuC0()`, which feeds the `stats: ... vcpu_c0=[…]` log line every 10 s.

### 3.2 Recording rules (`monitoring/prometheus-values.yaml`)

All rules are in the `serverFiles.recording_rules.yml` of the Prometheus chart values and are evaluated every 5 s.

**Thresholds** (group `hpa-poc-thresholds`). This is the only place the numbers 60 and 1 are defined:

```yaml
- record: hpa_poc:scale_out_cpu_util_threshold:percent
  expr: vector(60)
- record: hpa_poc:scale_in_c0_threshold:percent
  expr: vector(1)
```

`demo.sh` reads them back from Prometheus at the start of Part 2 and records them in `summary.env`. The HPA target is fixed at `1`, so
changing a threshold means editing these two rules and re-running `helm upgrade` (`./demo.sh setup`). No HPA change is needed.

**Per-vCPU C0** (group `hpa-poc-c0`):

```promql
pmd:vcpu_c0:percent =
    ( 100 * sum by (namespace, app, pod, queue) (rate(pmd_worker_busy_seconds_total[30s]))
          / sum by (namespace, app, pod, queue) (rate(pmd_worker_cpu_seconds_total[30s])) )
      and on (namespace, pod) (pmd_rx_mode_polling == 1)
  or
    ( 100 * sum by (namespace, app, pod, queue) (rate(pmd_worker_cpu_seconds_total[30s])) )
      and on (namespace, pod) (pmd_rx_mode_polling == 0)
```

* **Polling mode:** C0 = busy CPU ÷ thread CPU. A polling thread never leaves C0, so the useful share of its CPU time is the
  utilisation. This is the PoC version of the VPP busy-loop fraction.
* **Interrupt mode:** C0 = thread on-CPU seconds per second × 100. An interrupt-mode thread sleeps in `recv`, so on-CPU time ÷ wall time
  is C0 directly.

**Per pod and across pods:**

| Rule | Expression | Meaning |
|---|---|---|
| `pmd:pod_cpu_util:percent` | `avg by (namespace, app, pod) (pmd:vcpu_c0:percent)` | **Pod CPU utilisation** = average over its worker vCPUs |
| `pmd:pod_c0_max_vcpu:percent` | `max by (namespace, app, pod) (pmd:vcpu_c0:percent)` | Busiest vCPU in the pod |
| `pmd:cpu_util_max_pod:percent` | `max by (namespace, app) (pmd:pod_cpu_util:percent and on (namespace, pod) (pmd_draining == 0))` | **Max across pods**, draining pods excluded (scale-out input) |
| `pmd:c0_max_all_vcpus:percent` | `max by (namespace, app) (pmd:pod_c0_max_vcpu:percent and on (namespace, pod) (pmd_draining == 0))` | Max over **all vCPUs of all** non-draining pods. Below 1% means every vCPU is below 1% (scale-in input) |

**The signal** (`and` binds tighter than `or`, so the three branches are evaluated in order):

```promql
pmd:scaling_signal =
    clamp_min(pmd:cpu_util_max_pod:percent / scalar(hpa_poc:scale_out_cpu_util_threshold:percent), 1.15)
      and (pmd:cpu_util_max_pod:percent > scalar(hpa_poc:scale_out_cpu_util_threshold:percent))   # any pod > 60%  -> >= 1.15
  or
    (0 * pmd:c0_max_all_vcpus:percent)
      and (pmd:c0_max_all_vcpus:percent < scalar(hpa_poc:scale_in_c0_threshold:percent))          # all vCPUs < 1% -> 0
  or
    (0 * pmd:c0_max_all_vcpus:percent + 1)                                                        # otherwise      -> 1
```

The 1.15 floor keeps any scale-out value outside the HPA's default 10% tolerance. Without it, a pod at 62% would give 1.03, and the HPA
would ignore it.

The production rules in `core-upg-vpp/manifests/hpa-sriov/metrics/upf-scaling-rules.yaml` have the same shape (`upf:*`). Two
differences: they use `rate(...[1m])`, and per pod they pick `upf:vcpu_c0_hw:percent` (hardware C0) when `upf_c0_hw_valid == 1`, or
`upf:vcpu_c0_busy_loop:percent` otherwise.

### 3.3 Adapter rules (`monitoring/prometheus-adapter-values.yaml`)

Default rules are off (`rules.default: false`). The rules that matter:

| API | Metric name | Query | Used by |
|---|---|---|---|
| external | `pmd_scaling_signal` | `max(pmd:scaling_signal{<<.LabelMatchers>>}) by (namespace, app)` | **HPA `pmd-app`** (selector `app=pmd-app` arrives as label matchers) |
| external | `pmd_cpu_util_max_pod_percent`, `pmd_c0_max_all_vcpus_percent` | same pattern on the two max rules | Diagnostics |
| custom (pods) | `pmd_cpu_util_percent`, `pmd_c0_max_vcpu_percent` | per-pod rule values | Dashboards, `kubectl get --raw` |
| custom (pods) | `pmd_rx_packets_per_second`, `pmd_active_sessions`, `pmd_rx_queue_bytes`, `pmd_idle_poll_ratio` | rates and gauges per pod | Optional secondary HPA signals (commented out in the HPA) |

The HPA reads the signal at
`/apis/external.metrics.k8s.io/v1beta1/namespaces/hpa-poc/pmd_scaling_signal?labelSelector=app%3Dpmd-app`. `demo.sh` waits for that
endpoint to return a value before it checks the idle state.

### 3.4 Calibration in the PoC

Each `pmd-app` pod has a 1-CPU limit shared by its two worker threads. Each packet costs about 200 µs of thread CPU, so utilisation is
roughly `pod PPS × 200 µs ÷ 1 CPU`, plus a little loop overhead:

| Load | Approx. per-pod util | Observed (epycpwr00) |
|---|---|---|
| 60 sessions × 60 pps = 3,600 pps on one pod | ~72% | 76.5% |
| 3,600 pps spread over 4 pods | ~18% each | 17–21% |
| 4 sessions × 1 pps over 4 pods | ~0.02% | max vCPU 0.75% at detection, then ~0.05% |

### 3.5 Timing through the pipeline

| Stage | Interval |
|---|---|
| Prometheus scrape and rule evaluation | 5 s |
| `rate()` window | 30 s (the signal lags load by up to ~30 s) |
| Adapter relist | 15 s |
| HPA controller sync | Kubernetes default, 15 s |
| Steering layer EndpointSlice poll | 1 s |

---

## 4. HPA logic

### 4.1 The `pmd-app` HPA (`k8s/pmd-app/pmd-app.yaml`)

```yaml
minReplicas: 2
maxReplicas: 4            # = poc.dpdk.io/vf pool size
metrics:
  - type: External
    external:
      metric: {name: pmd_scaling_signal, selector: {matchLabels: {app: pmd-app}}}
      target: {type: Value, value: "1"}
behavior:
  scaleUp:   {stabilizationWindowSeconds: 15,  selectPolicy: Max, policies: [{type: Pods, value: 1, periodSeconds: 30}]}
  scaleDown: {stabilizationWindowSeconds: 300, selectPolicy: Min, policies: [{type: Pods, value: 1, periodSeconds: 30}]}
```

For an External metric with a `Value` target, the HPA computes `ratio = signal / 1`. If `|ratio − 1| ≤ 0.1` it keeps the current
replicas. Otherwise `desired = ceil(ratio × readyPods)`, where `readyPods` counts only Running and Ready pods of the target. The result
is clamped to `[minReplicas, maxReplicas]`, then shaped by `behavior`.

### 4.2 Decision states

```mermaid
stateDiagram-v2
  [*] --> Hold
  Hold --> ScaleOut: any non-draining pod util above 60% (signal at least 1.15)
  ScaleOut --> ScaleOut: still above 60%, next +1 pod after 30s
  ScaleOut --> Hold: max pod util back between 1% and 60% (signal 1)
  Hold --> InWindow: every vCPU of every pod below 1% (signal 0)
  InWindow --> Hold: any vCPU back to 1% or more within 300s
  InWindow --> ScaleIn: signal 0 for the whole 300s window
  ScaleIn --> ScaleIn: -1 pod per 30s, each victim drains
  ScaleIn --> Hold: replicas at minReplicas 2, or signal back to 1
  ScaleOut --> MaxReplicas: replicas reach 4
  MaxReplicas --> Hold: signal 1
```

| Condition | Signal | HPA math | Outcome |
|---|---|---|---|
| **Scale out:** `max over non-draining pods of pod util > 60%` | `max(util/60, 1.15)` | e.g. 76.49% → 1.27 → `ceil(1.27 × 2 ready) = 3` | +1 pod (policy: 1 pod per 30 s), repeated while any pod stays above 60%, up to 4 |
| **Hold band:** max pod util ≤ 60% and some vCPU ≥ 1% | `1` | within tolerance | Replicas unchanged. This band (1%–60%) prevents flapping |
| **Scale in:** C0 < 1% on every vCPU of every non-draining pod | `0` | `ceil(0 × ready) = 0` → clamped to `minReplicas` 2 | After the 300 s window, −1 pod per 30 s down to 2 |

### 4.3 Behaviour policies, and why they look like this

* **scaleUp: window 15 s, +1 pod per 30 s, `selectPolicy: Max`.** A new pod takes about 9 s to become Ready (EAL init is set to 5 s). Only
  Ready pods count in `ceil(signal × readyPods)` and attract new sessions. Adding one pod per 30 s lets the signal settle before the next
  step, which damps overshoot. Production uses a 60 s window and +1 pod per 60 s because EAL init, 1G hugepage mapping and the mlx5
  probe take tens of seconds.
* **scaleDown: window 300 s, −1 pod per 30 s, `selectPolicy: Min`.** The stabilization window uses the *highest* recommendation of the
  last 300 s. Scale-in therefore starts only after the signal has been 0 for a full 5 minutes, and any non-zero sample restarts the
  wait. Then one pod is removed every 30 s, so drains happen one at a time. `SCALE_DOWN_WINDOW=<s>` makes `demo.sh` patch the window
  for faster iteration. Production removes 1 pod per 300 s, because each drain may take up to 600 s.
* **Why the band cannot flap.** Scale-in requires an essentially idle deployment (every vCPU below 1%). Removing a pod from an idle
  deployment cannot push another pod above 60%, and adding a pod never makes another pod hotter.
* **Draining pods are excluded** from both max rules (`pmd_draining == 0`). A leaving pod neither holds the deployment up nor
  re-triggers scale-out.

### 4.4 The two contrast HPAs

| HPA | Target | Behaviour | What it shows |
|---|---|---|---|
| `testpmd-cpu` | `Resource` cpu `Utilization` 70%, 1..4, default behaviour | 500m used of a 500m request = 100% → scales to 4 at 0 PPS | Anti-pattern for polling PMDs |
| `pmd-app-irq-cpu` | `Resource` cpu `Utilization` 60%, 1..2, scaleDown window 300 s | Interrupt-mode pod uses ~2m CPU at idle → 0% → stays at 1 | A plain CPU HPA is fine when workers sleep |

---

## 5. Pod lifecycle

### 5.1 States of one `pmd-app` pod

```mermaid
stateDiagram-v2
  [*] --> Pending: HPA raises replicas
  Pending --> EalInit: scheduled (needs 1 CPU and 1 free poc.dpdk.io/vf)
  EalInit --> VfBind: EAL_INIT_DELAY 5s
  VfBind --> Mempool: open 1 SO_REUSEPORT socket per worker, VF_BIND_DELAY 1s
  Mempool --> Workers: touch 64 MiB (32768 x 2 KiB mbufs)
  Workers --> Ready: all workers spinning, /readyz 200
  Ready --> Draining: pod deleted, preStop POST /drain?wait=true
  Draining --> Drained: active sessions reach 0
  Draining --> Forced: DRAIN_TIMEOUT 120s expires
  Drained --> Exited: SIGTERM, workers stop, EXIT log
  Forced --> Exited: remaining sessions counted closed_forced
  Exited --> [*]: CPU and VF returned to the node
```

### 5.2 Readiness gating

* `/readyz` returns `503 initializing: pending=<phases>` until all four phases (`eal_init`, `vf_bind`, `mempool`, `workers`) are done.
  It returns `503 draining` once drain starts, and `200 ready` otherwise.
* `readinessProbe`: `GET /readyz` on `mgmt`, `periodSeconds: 2`, `failureThreshold: 1`, `successThreshold: 1`, so a state change is seen
  within about 2 s. `livenessProbe` (`/healthz`, initial delay 15 s, every 10 s, 3 failures) only checks that the process answers.
* `pmd_ready` = ready and not draining, and `pmd_init_phase_complete{phase}` expose the same state to Prometheus.
* Readiness matters for scaling in three places. Only Ready pods count in the HPA formula. Only Ready endpoints receive new sessions. A
  not-yet-Ready pod reports 0% utilisation, but because scale-out uses the max across pods, that 0% cannot pull the signal down.
* epycpwr00: pod started at 17:13:30 IST and was Ready at 17:13:39 IST. The log shows `INIT eal_init done` at +5.0 s, `vf_bind` at
  +6.0 s, `mempool` and `workers` at +6.03 s, then `READY`.

### 5.3 Scale-in: preStop drain, grace period, session drain, VF release

```mermaid
sequenceDiagram
  autonumber
  participant HPA
  participant RS as ReplicaSet
  participant K as kubelet
  participant P as pmd-app (victim)
  participant ES as EndpointSlice
  participant TG as trafficgen (steering)
  HPA->>RS: replicas 4 -> 3
  Note over RS: picks the pod with the lowest<br/>controller.kubernetes.io/pod-deletion-cost<br/>(= active sessions, synced every 5s)
  RS->>K: delete pod (grace 150s)
  K->>ES: endpoint ready=false, terminating=true
  K->>P: preStop: pmd-app drain --wait --timeout=120s
  P->>P: POST /drain?wait=true, draining=true, /readyz 503
  TG->>ES: poll (1s)
  TG->>TG: backend NOT READY, no new sessions, in-flight stay pinned
  loop until active_sessions == 0 (or 120s)
    TG->>P: DATA for pinned sessions
    P-->>TG: ACK
    TG->>P: FIN at end of session lifetime
    P-->>TG: FIN+ACK, session removed
  end
  P->>P: DRAIN complete, safe to release VF
  P-->>K: preStop returns 200, exit 0
  K->>P: SIGTERM
  P->>P: drain already complete, stop workers, EXIT closed_forced=0
  K->>K: release 1 CPU and 1 poc.dpdk.io/vf
  K->>ES: endpoint removed
  TG->>TG: backend REMOVED, lifetime totals logged (lost=0)
```

Details from the code:

* **Victim choice.** `deletionCostSync()` patches `controller.kubernetes.io/pod-deletion-cost` to the pod's active session count every
  5 s (Role `pmd-app-deletion-cost` allows `get`/`patch` on pods), and stops updating once draining. On scale-in, the ReplicaSet prefers
  the pod with the lowest cost, which is the one with the fewest sessions.
* **Order of events.** The kubelet runs preStop *before* SIGTERM. `pmd-app drain` posts `/drain?wait=true&timeout=120s` and blocks, with
  an HTTP client timeout of 130 s. `startDrain()` sets `draining`. From then on, `/readyz` is 503, `pmd_draining=1`, and a DATA packet
  for an **unknown** session gets `DATA|REJECT` instead of creating a session. Known sessions are served normally.
* **Session end.** A session leaves the table on FIN (`closed_fin`) or after `SESSION_IDLE_TIMEOUT=10s` without packets
  (`closed_idle`). When the active count reaches 0 while draining, `finishDrain()` logs `DRAIN: complete … safe to release VF`, and
  `/drain` returns 200.
* **SIGTERM handling.** `startDrain` is idempotent. If preStop already drained, the app exits immediately. If preStop failed or timed
  out, the app waits for the rest of the 120 s budget (`remainingDrain()`), then counts the leftover sessions as `closed_forced` and
  exits.
* **Grace period.** `terminationGracePeriodSeconds: 150` covers the preStop drain (120 s) plus SIGTERM handling. It counts from pod
  deletion and includes the preStop time.
* **VF release.** The PoC "VF" is an extended-resource count, so releasing it is just the kubelet freeing the allocation when the
  container exits. The next Pending pod can then be scheduled. In production the same moment returns the N4/N6 VF pair, the exclusive
  CPUs and the hugepages to the node, and whereabouts frees the addresses.

### 5.4 Steering layer behaviour on add and remove

trafficgen's `watchEndpoints()` lists `EndpointSlices` with `kubernetes.io/service-name=pmd-app` every second. The `pmd-app` Service
exists only for its EndpointSlice; data goes pod-to-pod.

| Event | Steering layer action | Log line |
|---|---|---|
| New endpoint appears (not Ready) | Added to the backend table with the next discovery `order` | `STEER: backend discovered pod=… ready=false` |
| Endpoint turns Ready | Eligible for **new** sessions | `STEER: backend pod=… READY: now receives new sessions` |
| Endpoint turns not Ready / terminating | No new sessions. Existing sessions keep sending to it until FIN | `STEER: backend pod=… NOT READY (terminating=true) … N in-flight sessions stay pinned` |
| Endpoint disappears | Marked `gone`, per-backend totals printed | `STEER: backend pod=… REMOVED from EndpointSlice. lifetime totals: …` |

How a new session is assigned (`pick()`):

* **`--steer hash`** (default): rendezvous (highest random weight) hashing. Score = FNV-64a of `"<sessionID>|<podIP>"`, and the highest
  score among Ready backends wins. Adding or removing a backend only remaps the sessions that hash to it. Because sessions are pinned
  once started, only *new* sessions ever move.
* **`--steer pin`**: every new session goes to the Ready backend with the lowest discovery order, normally the oldest pod. This creates
  the hot spot in Part 2c. Pods added later get no sessions in pin mode.

Changing the load profile (`/load?sessions=&pps=&steer=`) affects only new sessions; existing sessions run to completion. That is why
utilisation falls gradually after a profile change, not instantly.

Loss accounting: each session counts `sent` and `acked`. After its lifetime it waits 500 ms for in-flight acks, then sends FIN up to
10 times until `FIN|ACK`. `lost = sent − acked` is recorded per session and per backend. A `REJECT` reply marks the session as rejected.
A rejection can only happen in the gap of up to 1 s between a pod starting to drain and trafficgen's next EndpointSlice poll.

---

## 6. Demo walkthrough and epycpwr00 results

### 6.1 Flow of `demo.sh all`

```mermaid
flowchart TB
  A["setup<br/>[kind create] - preflight - build/load or push images<br/>metrics-server if missing - Prometheus + Adapter (helm)<br/>advertise poc.dpdk.io/vf=4 - wait for metrics APIs"] --> B
  B["Part 1<br/>testpmd + CPU HPA 70%<br/>wait up to 240s for 4 ready replicas<br/>print RX-packets / Rx-pps, delete"] --> C
  C["Part 2 start<br/>apply pmd-app + HPA, pmd-app-irq + HPA, trafficgen<br/>read thresholds from Prometheus<br/>start log followers + 5s HPA timeline"] --> D
  D["2a readiness gating<br/>print INIT / READY log lines"] --> E
  E["2b idle<br/>wait for external metric, HPA at 2<br/>kubectl top: cgroup CPU vs useful util"] --> F
  F["2c hot spot<br/>tg load --sessions 60 --pps 60 --steer pin<br/>until 4 replicas Ready (max 420s)"] --> G
  G["2d spread<br/>tg load --steer hash<br/>observe 120s, replicas must not change"] --> H
  H["2e load drop<br/>tg load --sessions 4 --pps 1<br/>wait for signal 0, then until 2 pods remain"] --> I
  I["evidence<br/>HPA events, trafficgen stats, drain logs,<br/>steering view, Prometheus range export, PNG<br/>PASS/FAIL verdict"]
```

Every run writes to `evidence/run-<UTC timestamp>/`: `demo.log`, `summary.env` (epoch markers and results), `hpa-timeline.log` (every
5 s: replicas, signal, per-pod utilisation and max-vCPU C0), `replicas.tsv`, `pods/*.log`, `hpa-events-*.txt`, `trafficgen-stats.json`,
`prom/*.json` (range queries), and `hpa-dpdk-demo.png` if matplotlib is available.

### 6.2 Phase by phase

| Phase | What `demo.sh` does | What to expect | epycpwr00 (times IST) |
|---|---|---|---|
| **setup** | `preflight` checks tools, server ≥ 1.24, `nodes/status` patch rights, node CPU (warns below 6), and whether another provider owns the custom/external metrics APIs. Then images, metrics-server only if `metrics.k8s.io` is missing, Helm installs, the VF patch, and a wait for the APIs | `node <X> VF pool: 4 x poc.dpdk.io/vf` | 7-node kubeadm cluster, server v1.34.13. VF pool on `epycpwr03` (192 CPUs). metrics-server installed. Images preloaded (`SKIP_IMAGE_BUILD=1`) |
| **Part 1** | Applies testpmd + `testpmd-cpu`, prints HPA and `kubectl top` every 15 s, then reads testpmd's 30 s port stats | `cpu: 100%/70%`, replicas climb to 4, `RX-packets: 0`, `Rx-pps: 0` | 500m of 500m used per pod. Rescaled to 2 at 17:11:09, 3 at 17:11:55, 4 at 17:12:40. 4 ready about 137 s after start. **1 → 4 at 0 PPS** |
| **2a readiness** | Prints the first pod's `starting / INIT / READY` lines, start time vs Ready transition | Ready shortly after the four phases | Started 17:13:30, Ready 17:13:39 |
| **2b idle** | Waits for the external metric and for the HPA to sit at 2, then shows `kubectl top`, both HPAs, and per-pod utilisation and C0 | Polling pods at their 1-core limit, useful util ~0%, signal 0, held at 2. Interrupt pod ~0 CPU, its CPU HPA at 1 | `pmd-app` pods **1001m / 1000m** cgroup CPU, util 0.00%, C0 0.00%, signal 0, **held at 2**. `pmd-app-irq` **2m**, `cpu: 0%/60%`, **stays at 1** |
| **2c hot spot** | `tg load --sessions 60 --pps 60 --steer pin`. Records average vs max utilisation at the first scale-out | One pod around 75%, others 0%. Average below 60% but max above 60%. Scales out one pod per 30 s to 4, because pinning keeps the first pod hot | 3,600 pps on one pod. First scale-out decision after **44 s**: average **38.25%**, max **76.49%**, signal 1.27–1.28. HPA events 17:15:15 (→3) and 17:15:45 (→4). **2 → 4 in 88 s** |
| **2d spread** | `tg load --steer hash`, observes for 120 s | New sessions spread out. The old pod cools as its pinned sessions end. Utilisation settles in the 1–60% band, replicas unchanged | Max pod util 68.7% → 41.1% → ~20% as pinned sessions finished (signal briefly 1.15, but already at `maxReplicas`). All 4 pods at 17–21%, signal 1. **4 → 4, no flapping** |
| **2e load drop** | `tg load --sessions 4 --pps 1`, waits for signal 0, then polls every 15 s until 2 pods remain | C0 below 1% everywhere after older sessions end and the 30 s rate window passes. Nothing for 300 s, then 4 → 3 → 2, 30 s apart, each with a drain | Signal 0 after **76 s** (17:19:25; max vCPU 0.75%, avg util 0.15%, max util 0.37%). HPA events **17:24:16 (→3)** and **17:24:46 (→2)**. The demo recorded the first decision 303 s after C0 < 1%, and the scale-in finished after 351 s |
| **evidence** | Collects everything above and computes the verdict | `PART 2 RESULT: PASS` if: idle held at 2, hot-spot avg < 60 < max, spread held, irq HPA at 1, max replicas ≥ 3, final 2, ≥ 1 pod drained, 0 lost, 0 rejected, 0 forced | **PASS** (all four `check_*` flags = 1) |

### 6.3 Drain evidence from epycpwr00

| Victim | Drain entered (IST) | In-flight | Drain time | Steering view | Exit line |
|---|---|---|---|---|---|
| `pmd-app-…-2rskn` | 17:24:16.26 | 1 session | **3.7 s** | NOT READY at +0.5 s, REMOVED at 17:24:20.76 | `sessions_created=55 closed_fin=55 closed_idle=0 closed_forced=0 rx=114044 tx=114044 seq_gaps=0` |
| `pmd-app-…-lldkm` | 17:24:46.32 | 1 session | **27.9 s** | NOT READY at +0.5 s, REMOVED at 17:25:14.97 | `sessions_created=58 closed_fin=58 closed_idle=0 closed_forced=0 rx=113615 tx=113615 seq_gaps=0` |

Both drains started with `reason=control-api` (the preStop hook). `SIGNAL terminated` came about 7 ms after `DRAIN: complete`, which
confirms that preStop runs to completion before SIGTERM.

### 6.4 epycpwr00 results (real run)

Run `run-20261215T113842Z-epycpwr00`, 15 Dec 2026, 17:08:42–17:25:26 IST. Context `kubernetes-admin@kubernetes`, Kubernetes v1.34.13,
namespace `hpa-poc`, workloads pinned to `epycpwr03` with `WORKLOAD_NODE` (that option exists only on the run branch; see section 7.3).
Thresholds 60 (out) and 1 (in).

| Phase | Result |
|---|---|
| Part 1: testpmd, Resource CPU HPA, 0 PPS | 1 → 4 replicas, CPU 100%/70%, RX-packets 0, Rx-pps 0 (anti-pattern) |
| 2b idle, polling pmd-app | cgroup CPU 1001m / 1000m per pod; useful util 0.00%, C0 0.00%; held at minReplicas 2 |
| 2b idle, interrupt-mode pmd-app-irq (Resource CPU HPA 60%) | 2m cgroup CPU, 0%/60%, stays at 1 |
| 2c hot spot (60 sessions × 60 pps pinned to one pod) | First scale-out after 44 s: avg util 38.25% (< 60), max 76.49% (> 60); 2 → 3 → 4 in 88 s |
| 2d spread (hash steering) | Replicas 4 → 4 over 120 s, no flapping |
| 2e load drop (4 sessions × 1 pps) | C0 < 1% on every vCPU of every pod after 76 s (max 0.75%, avg util 0.15%, max util 0.37%) |
| Scale-in | First decision 303 s after C0 < 1% (300 s window), 4 → 3 → 2, 351 s total; 2 pods drained (3.7 s, 27.9 s), `closed_forced=0` |
| Packet loss | trafficgen sent 835,196, acked 835,196, lost 0, rejected sessions 0, forced closes 0 |

Per-backend totals: `8b562` 210 sessions / 491,205 packets (the pinned hot pod), `xpkzq` 62 / 116,345, `2rskn` 55 / 113,989 (drained),
`lldkm` 58 / 113,557 (drained), all with 0 lost. RX-queue overflow drops on the surviving pods were 0.

Earlier recorded runs on `main` gave matching results: kind (`evidence/run-20261214T120759Z/`, hot pod 73.93% vs average 36.97%,
858,681 packets, 0 lost) and the existing-cluster path against kind (`evidence/run-20261215T051338Z/`).

---

## 7. How to run it

### 7.1 Prerequisites

`kubectl`, `helm` 3, `jq`, and for kind also `kind` (≥ 0.29) and Docker or Podman. You need about 6 free CPUs on one node: part 2 runs
up to 4 pods that each pin 1 CPU, next to Prometheus and trafficgen. Internet access is needed for the Helm charts (`prometheus-community`),
the metrics-server manifest and the base images; mirror them for air-gapped clusters. Optional: `python3` with matplotlib for the PNG
(`PLOT_PYTHON`).

### 7.2 On kind (default)

```bash
cd poc/hpa-dpdk
make demo                       # = ./demo.sh all: kind cluster hpa-dpdk + add-ons + part 1 + part 2 (about 20 min)
SCALE_DOWN_WINDOW=60 make demo  # shorter scale-in stabilization for iteration
./demo.sh part2                 # re-run part 2 only (it deletes and re-applies the part 2 workloads)
make validate                   # kubeconform, helm template, promtool rule tests (PoC + production)
make clean                      # kind delete cluster --name hpa-dpdk
```

`kind-cluster.yaml` is a single control-plane node with `kubeProxyMode: nftables`, because some cloud kernels lack `xt_statistic`. If
pods are stuck in `ImagePullBackOff` on a cloud VM, an `iptables-legacy` FORWARD policy of DROP may be blocking the kind bridge
(`sudo iptables-legacy -P FORWARD ACCEPT`).

### 7.3 On an existing cluster

Setting `KUBE_CONTEXT` selects existing-cluster mode. Nothing is created or deleted outside the `hpa-poc` namespace, the monitoring
namespace, metrics-server (only if missing) and the VF patch on one node's status.

```bash
cd poc/hpa-dpdk
export KUBE_CONTEXT=<context>
export REGISTRY=registry.example.com/hpa-poc   # build, tag <REGISTRY>/hpa-dpdk-app:$IMAGE_TAG and <REGISTRY>/testpmd:$IMAGE_TAG, push
export PLATFORM=linux/amd64                    # only if the build host differs from the nodes
./demo.sh preflight                            # read-only checks
./demo.sh render                               # print the manifests that would be applied (no cluster access)
./demo.sh all                                  # setup + part 1 + part 2
```

Without a registry, preload the images on the node (`docker save poc/hpa-dpdk-app:dev | ctr -n k8s.io images import -`) and set
`SKIP_IMAGE_BUILD=1`, which is how epycpwr00 was run.

The context needs rights to create namespaces, cluster roles and APIServices, and to patch `nodes/status`.

| Variable | Default | Meaning |
|---|---|---|
| `KUBE_CONTEXT` | unset | Existing-cluster mode. Unset means kind cluster `$CLUSTER` (`hpa-dpdk`, context `kind-hpa-dpdk`) |
| `REGISTRY`, `IMAGE_TAG` | unset, `dev` | Push target; pull policy becomes `Always` |
| `SKIP_IMAGE_BUILD=1` | `0` | Use `IMG_APP` / `IMG_TESTPMD` as they are |
| `IMG_APP`, `IMG_TESTPMD` | `poc/hpa-dpdk-app:dev`, `poc/testpmd:dev` (or registry names) | Image references written into the manifests |
| `PLATFORM`, `CONTAINER_CLI`, `IMAGE_PULL_POLICY` | unset, `docker`, `IfNotPresent` / `Always` | Build platform, `docker` or `podman`, pull policy |
| `VF_RESOURCE`, `VF_POOL`, `VF_NODE` | `poc.dpdk.io/vf`, `4`, first Ready untainted worker | Emulated VF pool. Keep `VF_POOL=4`, because the HPA `maxReplicas` is 4 and Part 2c waits for `VF_POOL` replicas |
| `ADVERTISE_VF=0` | `1` | Do not patch a node; use `VF_RESOURCE` as a real device plugin advertises it |
| `MON_NS` | `monitoring` | Namespace for Prometheus and the Adapter |
| `METRICS_SERVER_MANIFEST` | upstream v0.7.2 URL | URL or file. Used only if `metrics.k8s.io` is not served |
| `ALLOW_METRICS_API_TAKEOVER=1` | `0` | Let the Adapter replace another provider (for example KEDA) of `custom/external.metrics.k8s.io`. Refused by default |
| `SCALE_DOWN_WINDOW` | `300` | Patched into the `pmd-app` HPA scaleDown window |
| `HOT_SESSIONS`, `HOT_PPS`, `LOW_SESSIONS`, `LOW_PPS` | `60`, `60`, `4`, `1` | Scenario load |
| `LOG_DIR` | `evidence/run-<ts>` | Evidence directory |
| `WORKLOAD_NODE` | unset | **Run branch only** (`cursor/hpa-dpdk-epycpwr-run-7083`, not on `main`): adds a `nodeSelector` that pins testpmd, pmd-app and trafficgen to one node, for example when only that node has the images |

### 7.4 Teardown

```bash
./demo.sh teardown                                              # delete namespace hpa-poc, remove the VF resource from node status
TEARDOWN_MONITORING=1 TEARDOWN_METRICS_SERVER=1 ./demo.sh teardown   # also uninstall Prometheus + Adapter (and the namespace if empty) and metrics-server
make clean                                                      # kind only: delete the cluster
```

Teardown removes `VF_RESOURCE` from every node that advertises it, when `ADVERTISE_VF=1`. Do not point `VF_RESOURCE` at a real
device-plugin resource unless `ADVERTISE_VF=0`. The epycpwr00 deployment was left running after the run (pmd-app 2, pmd-app-irq 1,
trafficgen 1, Prometheus and Adapter in `monitoring`, metrics-server in `kube-system`).

---

## 8. Known limitations and differences from production

### 8.1 What the PoC does not model

* **No SR-IOV hardware.** The VF is an extended-resource counter patched onto node status: no device plugin, no VF driver binding, no
  RDMA device, no NUMA alignment (topology manager), no hugepages. Scheduling limits are realistic; data-path effects are not.
* **No N3 tap and no N4/N6 split.** All traffic is the PoC's own UDP protocol on the pod's `eth0`: no GTP-U, no PFCP, no macvlan or tc
  wiring. The tap path, with its ~1–3 Mpps per queue ceiling, is exercised only by the production scripts.
* **Synthetic work.** `WORK_PER_PACKET=200us` makes utilisation proportional to PPS. Real per-packet cost varies with packet size, PDR
  count and cache behaviour. Thresholds must be recalibrated against the real per-pod zero-loss rate (production open question 11).
* **Software C0 only.** C0 is busy CPU ÷ thread CPU, read from the kernel. The hardware path (MPERF/TSC via `upf-cstate-exporter`,
  `upf_c0_hw_valid` selection, `pmd-mgmt monitor`) is covered by promtool tests only.
* **A "vCPU" is a worker thread, not an exclusive core.** Two workers share one CPU of CFS quota (`cpu: "1"`, `WORKERS=2`). On nodes with
  the static CPU manager the pod is Guaranteed with an integer CPU, so it gets one exclusive core, but still not one core per worker.
  Production gives each VPP worker its own isolated core.
* **Steering is a stand-in.** trafficgen polls the EndpointSlice every second and hashes sessions. In production the SMF/NRF chooses the
  UPF for new sessions, each replica needs its own addresses and UE pool route, and drain hooks must withdraw it from the NRF or BGP.
  The up-to-1 s poll gap is a small window in which a new session could be rejected by a draining pod (none were in the recorded runs).
* **Short sessions.** Sessions last 20–60 s, so drains finish in seconds. PDU sessions can last hours, so the production 600 s drain
  budget may end in forced closes unless the SMF releases or relocates sessions (open question 10).

### 8.2 Behaviour to be aware of

* **Hot-pod hazard.** With pinned sessions, adding pods does not cool the hot pod until its sessions end. The signal stays above 1.15,
  and the HPA keeps adding pods up to `maxReplicas`. Part 2c shows this on purpose; in 2d the signal touched 1.15 again while already at
  4 pods (open question 8).
* **Scale-in only at near-idle.** Any vCPU at 1% or more on any pod blocks scale-in. A deployment scaled out at peak returns to
  `minReplicas` only when traffic is nearly zero (open question 4).
* **"Pod utilisation" is the average of the pod's vCPUs.** One saturated worker (RSS imbalance) next to an idle one shows 50%. Using the
  max vCPU instead is a one-line rule change (open question 6).
* **Missing signal means no scaling.** If Prometheus or the Adapter is down, or no `pmd-app` series exist, the HPA reports
  `FailedGetExternalMetric` and keeps the current replica count. epycpwr00 shows this for the first seconds after the HPA was created,
  before the first scrape. The PoC's Prometheus is a single replica without persistence; production needs HA for the scaling path.
* **Cluster-wide metrics APIs.** The Adapter takes over `custom.metrics.k8s.io` and `external.metrics.k8s.io`, which conflicts with KEDA
  or another adapter. `preflight` refuses unless `ALLOW_METRICS_API_TAKEOVER=1`.
* **VF pool equals `maxReplicas`.** With `maxSurge: 1`, `maxUnavailable: 0` and all 4 VFs in use, a rolling update's surge pod stays
  Pending, so the rollout stalls at 4 replicas. Production sizes the pool one VF pair larger than the pods per node for this reason.
* **Fixed demo assumptions.** `MIN_REPLICAS=2` is hard-coded in `demo.sh`. Part 2c waits for `VF_POOL` replicas, so `VF_POOL` must
  stay 4 to match the HPA. `render` does not apply the `SCALE_DOWN_WINDOW` patch.

### 8.3 Parameter differences

| Parameter | PoC | Production |
|---|---|---|
| Replicas | min 2 / max 4 | min 2 / max 14 |
| scaleUp | window 15 s, +1 pod / 30 s | window 60 s, +1 pod / 60 s |
| scaleDown | window 300 s, −1 pod / 30 s | window 300 s, −1 pod / 300 s |
| `rate()` window | 30 s | 1 m |
| Drain timeout / grace period | 120 s / 150 s | 600 s / 720 s |
| Readiness | `/readyz` HTTP, every 2 s | `upf_ready.sh` exec, every 5 s, `successThreshold: 2`, plus a 5 min `startupProbe` |
| Victim selection | `pod-deletion-cost` = sessions | ReplicaSet default |
| Pod size | 1 CPU, 256 Mi, 1 VF | 16 CPUs, 8 Gi, 4 Gi 1G hugepages, N4 + N6 VF, privileged |
| Thresholds | `hpa_poc:*` rules in `monitoring/prometheus-values.yaml` | `upf:*` rules in `metrics/upf-scaling-rules.yaml` |

---

## 9. One scale-out and one scale-in, end to end

```mermaid
sequenceDiagram
  autonumber
  participant TG as trafficgen
  participant P1 as pmd-app pod A
  participant PR as Prometheus
  participant AD as Adapter
  participant H as HPA pmd-app
  participant K as Deployment / kubelet
  participant PN as new pod C

  Note over TG,PN: Scale-out (2 pods to 3)
  TG->>P1: 3,600 pps pinned to pod A
  PR->>P1: scrape busy and CPU seconds (5s)
  PR->>PR: pod A util 76% above 60%, signal = max(76/60, 1.15) = 1.27
  H->>AD: GET pmd_scaling_signal (app=pmd-app)
  AD->>PR: max(pmd:scaling_signal) by (namespace, app)
  AD-->>H: 1.27
  H->>K: ceil(1.27 x 2 ready) = 3, policy allows +1 per 30s
  K->>PN: schedule (1 CPU + 1 poc.dpdk.io/vf)
  PN->>PN: EAL, VF bind, mempool, workers, /readyz 200 (about 9s)
  K-->>TG: EndpointSlice ready=true (seen within 1s)
  TG->>PN: new sessions (hash mode), A keeps its pinned sessions

  Note over TG,PN: Scale-in (3 pods to 2)
  TG->>P1: load drops to 4 sessions x 1 pps
  PR->>PR: every vCPU of every pod below 1%, signal = 0
  AD-->>H: 0
  H->>H: recommendation minReplicas 2, held for the 300s window
  H->>K: replicas 3 to 2 (-1 per 30s)
  K->>PN: delete lowest pod-deletion-cost pod, preStop drain
  PN->>PN: draining, /readyz 503, new sessions rejected
  K-->>TG: endpoint not ready, terminating
  TG->>PN: only pinned in-flight sessions until FIN
  PN-->>K: drain complete (0 sessions), preStop exits
  K->>PN: SIGTERM, exit, CPU and VF released
  K-->>TG: endpoint removed, backend totals lost=0
```
