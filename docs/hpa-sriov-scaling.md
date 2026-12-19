# Horizontal autoscaling for the VPP/DPDK UPF on ConnectX-7 SR-IOV

This document adapts a generic "HPA for DPDK applications" design to this
repository's UPF. It covers the production reference manifests under
`core-upg-vpp/manifests/hpa-sriov/` and the runnable kind PoC under
`poc/hpa-dpdk/`. Where the repository does not answer a question, the
assumption is stated explicitly and listed under [Open questions](#open-questions).

**The scaling rule in one paragraph.** The HPA scales on CPU utilisation,
measured as per-vCPU **C0** (non-idle residency) of the UPF pod's cores:

* **Scale out** when the CPU utilisation of **any** UPF pod is above **60%**
  (the maximum across pods, not the average).
* **Scale in** only when C0 is below **1%** on **every** vCPU of **every** UPF
  pod. This floors at `minReplicas`, keeps a 300s stabilization window, and
  each victim drains through preStop.
* Otherwise **hold**. The band between 1% and 60% prevents flapping.

Both thresholds are defined once, in `metrics/upf-scaling-rules.yaml` (production) or
`monitoring/prometheus-values.yaml` (PoC). A polling DPDK worker never leaves C0, so
hardware C0 is used only when idle workers can actually sleep (VPP rx-mode
adaptive or interrupt, or `pmd-mgmt monitor`). Plain polling workers fall back
to the VPP busy-loop fraction.

## 1. What the repository has today

| Area | Finding | Evidence |
|---|---|---|
| Data-plane framework | FD.io **VPP 24.02** (with `fpp-vpp` patches) and Travelping **UPG-VPP v2.0.0** (`upf_plugin.so`), DPDK 23.11 built by VPP. AMD EPYC patches add PMD power-monitor (`pmd-mgmt monitor`, MWAITX), `empty-polls`, and an **mlx5 fix for spurious monitor wakeups** (`patches/dpdk/0005`) | `core-upg-vpp/build/Dockerfile`, `patches/` |
| NIC | **NVIDIA ConnectX-7** (PF `15b3:1021`, VF `15b3:101e`) on PFs `ens6f0np0` and `ens6f1np1`, driven by the **mlx5 bifurcated PMD** (`libibverbs-dev` in the image build). VPP patch 0003 skips UIO binding for `15b3:1021`. | `manifests/configMap.yaml`, `patches/vpp/0003-*` |
| SR-IOV plumbing | Standalone SR-IOV device plugin (DaemonSet + ConfigMap), Multus NADs with host-local IPAM | `manifests/sriovdp-daemonset.yaml`, `manifests/sriov-crd.yaml` |
| Interface layout | Bare-metal scripts: **N3 and N6 are DPDK VFs, N4 is a VPP tap** (`create tap ... host-if-name n4`). The target layout is different (section 3). | `scripts/vpp/vpp_upf_config.sh`, `generate_vpp_conf.sh` |
| Deployment | Plain manifests. `Deployment/upf`, 14 replicas, Guaranteed QoS: 16 CPUs, 4Gi of 1G hugepages, `power.amdepyc.com/performance: 16`, privileged | `manifests/upf_deployment.yaml` |
| Process lifecycle | The container **sleeps**. VPP is started out-of-band by `k8s_upf_runner.py` → `kubectl exec launch_upf.sh` | `scripts/k8sctrl/` |
| Control API / metrics | None over the network. `dpdk { telemetry }` is on, but no exporter or Prometheus config exists | `scripts/vpp/` |
| Upstream traffic | No LB/BGP/ECMP. Every pod uses the same N3/N4/N6 addresses (`192.168.72.201`, `.70.201`, `.73.201`) | `scripts/vpp/vpp_upf_config.sh`, `scripts/trex/` |

Three things block HPA today: HPA-created replicas never start VPP, all
replicas share one identity, and nothing exposes metrics or a drain API. The
lifecycle scripts in `scripts/k8s-lifecycle/` address all three. The bare-metal
scripts and `manifests/upf_deployment.yaml` are unchanged.

## 2. Target architecture

```
                 ┌──── Prometheus ◄── :8080 ctl API (sessions, drain, worker busy clocks, rx-mode, N3 tap + VF counters)
                 │        ▲  ▲  ▲  ◄── :9103 vpp_prometheus_export (per-interface rx/tx/rx-miss: n4, n6, tap3)
                 │        │  │  └───── :9809 upf-cstate-exporter (per-vCPU hardware C0, node DaemonSet)
                 │        │  └──────── :9808 sriov-metrics-exporter (VF counters from the PF)
                 │   recording rules: per-vCPU C0 → max across pods / all vCPUs → upf:scaling_signal
                 ▼
     Prometheus Adapter ── external.metrics.k8s.io ──► HPA (External upf_scaling_signal, target 1)
                                                         │ scale (+1/min out, -1/5min in after 300s)
  SMF / NRF (selects the UPF for NEW sessions)           ▼
        │ PFCP                      Deployment upf-hpa (1 pod = 1 UPF instance, own N3/N4/N6 addresses)
        │                           ┌───────────────────────────────────────────────────────────────┐
        └──── N4 ── PF0 ── VF ─────►│ n4-net  CX-7 VF, mlx5 PMD (VPP n4)  PFCP endpoint              │
  gNB ─ N3 GTP-U ─ PF0 ─ macvlan ──►│ n3-net ══tc mirred══ vpp-n3 ═tapv2═ VPP tap3  GTP-U endpoint    │
  DN ── N6 ─────── PF1 ── VF ──────►│ n6-net  CX-7 VF, mlx5 PMD (VPP n6)                              │
                                    │ eth0 (cluster CNI): ctl API, metrics   workers on isolated     │
                                    │ readiness: upf_ready.sh  preStop: drain  cores + 1G HP, NUMA   │
                                    └───────────────────────────────────────────────────────────────┘
```

## 3. Interfaces: ConnectX-7 VFs for N4/N6, tap for N3

### 3.1 SR-IOV on ConnectX-7 (mlx5 bifurcated)

`sriov/sriov-node-policy-cx7.yaml` is the primary policy:

| Field | N4 (`upf-n4-cx7`) | N6 (`upf-n6-cx7`) | Why |
|---|---|---|---|
| `resourceName` | `mlx_vf_n4_dpdk` | `mlx_vf_n6_dpdk` | one VF of each per pod |
| `nicSelector` | `vendor: 15b3`, `deviceID: 1021`, `pfNames: [ens6f0np0]` | same, `ens6f1np1` | `deviceID` is the PF ID; its VFs are `101e` |
| `deviceType` / `isRdma` | `netdevice` / `true` | same | mlx5 PMD drives the VF through rdma-core; the VF stays on `mlx5_core`. **No vfio-pci** |
| `eSwitchMode` / `linkType` | `legacy` / `eth` | same | classic SR-IOV. `switchdev` is only for OVS/TC offload |
| `numVfs` | 8 | 8 | 7 pods per node (112 isolated CPUs / 16) + 1 for `maxSurge` |
| `mtu` | 9000 | 9000 | PF MTU is the ceiling for VFs and for the N3 macvlan |

`SriovNetwork` (`sriov-networks.yaml`) sets `trust: on` (VPP sets
promiscuous mode and the MAC), `spoofChk: off`, and `linkState: enable`. IPAM
is **whereabouts**, which gives each replica a unique address cluster-wide.
host-local would hand out duplicates across nodes. `sriov-pool-config.yaml` sets
`rdmaMode: exclusive`, so each pod sees only its own VF's RDMA device. The
vfio-pci policy is kept only as `alternatives/sriov-node-policy-vfio-pci.yaml`
for Intel/Broadcom NICs. Binding a ConnectX VF to vfio-pci breaks the mlx5 PMD.

Node and image prerequisites. The operator does none of these:

* **Firmware:** `mlxconfig -d <PF> set SRIOV_EN=1 NUM_OF_VFS=<n ≥ numVfs>`, then
  reboot. `NUM_OF_VFS` is the firmware ceiling, and `numVfs` creates the VFs.
* **Drivers:** inbox or MLNX_OFED `mlx5_core` + `mlx5_ib` on the host.
* **Image:** rdma-core in the image (`libibverbs1`, `libmlx5-1`,
  `ibverbs-providers`) and a DPDK built with `net/mlx5` (needs `libibverbs-dev`
  at build time, which the Dockerfile already installs). Upstream VPP skips
  UIO binding for `101e` (CX-6 family range) and patch 0003 adds the PF `1021`.
  Verify both in the built image.
* **NUMA:** 1G hugepages and isolated cores on the CX-7's NUMA node
  (`/sys/class/net/ens6f0np0/device/numa_node`). With
  `topologyManagerPolicy: single-numa-node`, a pod is admitted only if its
  CPUs, hugepages and both VFs are on one NUMA node (see
  `node-tuning/kubelet-config.yaml`).
* **Alternative:** the NVIDIA Network Operator (NicClusterPolicy with the
  bundled SR-IOV operator) manages MOFED and the device plugins. The policy
  content stays the same.

`upf_entrypoint.sh` refuses to start if a VF is not on `mlx5_core`, has no RDMA
device, or `/dev/infiniband/uverbs*` is missing. `upf_ready.sh` keeps checking
the driver binding and the RDMA device.

### 3.2 N3 over a tap

N3 is not a VF. A Multus **macvlan** on PF `ens6f0np0` (`n3-macvlan` NAD,
whereabouts range `192.168.72.200-239`) brings the N3 VLAN into the pod as
`n3-net`. VPP creates `tap3` (tapv2, host side `vpp-n3`, one RX queue per
worker), and the entrypoint wires them together at L2:

```
gNB ─GTP-U→ PF ens6f0np0 ─macvlan→ n3-net ─(tc ingress mirred redirect)→ vpp-n3 ─tapv2→ VPP tap3 (N3 IP, macvlan MAC)
VPP tap3 → vpp-n3 ─(tc ingress mirred redirect)→ n3-net ─macvlan→ PF → gNB
```

* VPP owns the N3 address. The entrypoint reads it from the
  `k8s.v1.cni.cncf.io/network-status` annotation (downward-API file), flushes
  it from the kernel, and gives `tap3` the macvlan's MAC. The kernel only moves
  frames (no routing, ARP, conntrack or rp_filter in the path).
* **How GTP-U reaches a replica.** The UPF advertises its own N3 address as
  the F-TEID in PFCP session responses (`upf gtpu endpoint ip <N3 IP>`), so
  the gNB sends each session's GTP-U straight to the replica that owns it. No
  ECMP or anycast is involved. Each replica needs a unique, routable N3 address.
* **Per-replica addressing:** N3 `192.168.72.200-239`, N4 `192.168.70.200-239`,
  N6 `192.168.73.200-239` (whereabouts; the subnets are the repo's, the ranges
  are placeholders). The PFCP endpoint binds to the N4 VF address. The node-id
  comes from `UPF_NODE_ID`.
* **VF count:** each pod takes only one N4 VF and one N6 VF. N3 needs no VF.
* **Metrics:** VPP counters for `tap3` come from the stats exporter (`/if/rx`,
  `/if/rx-miss`, `/if/drops`). Kernel counters for `n3-net` and `vpp-n3`
  (packets, bytes, drops) are exported as `upf_n3_kernel_*_total`, next to the VF
  counters.
* **Drain:** the macvlan, the tc wiring and the N3 address live as long as the
  container. During the preStop drain, GTP-U for remaining sessions keeps
  flowing, and only new-session attraction is withdrawn (section 7).
* **Performance:** a tap costs a kernel crossing per packet (vhost-net
  virtqueues), typically about 1–3 Mpps per queue versus tens of Mpps on a VF.
  Size N3 against that, or see open question 1.

The k8s-specific generator `scripts/k8s-lifecycle/upf_k8s_vpp_conf.sh` writes
`startup.conf` and the UPF CLI for this layout: DPDK `n4` (1 queue) and `n6`
(one queue per worker), `create tap id 3`, the PFCP endpoint on N4, the GTP-U
endpoint on N3, and `statseg { per-node-counters on }` for the busy metric. It
also writes `set interface rx-mode <if> adaptive|interrupt` when
`UPF_RX_MODE` is not `polling`, and adds `pmd-mgmt monitor` when
`UPF_PMD_MGMT=on`. The bare-metal `generate_vpp_conf.sh` and
`vpp_upf_config.sh` are untouched.

## 4. Scaling on CPU utilisation

### 4.1 The PMD caveat

A DPDK worker in polling mode spins on its RX queue. Its cgroup CPU is 100% at
0 PPS, and **the core never leaves C0**, so neither `container_cpu_usage` nor
hardware C-state residency says anything about load. PoC part 1 shows a
`type: Resource` CPU HPA scaling real `dpdk-testpmd` from 1 to 4 replicas at 0 PPS.
CPU utilisation therefore has to be defined on something that does follow
load:

| Worker mode | cgroup CPU | Hardware C0 (MPERF/TSC) | Busy-loop fraction | Used for scaling |
|---|---|---|---|---|
| `UPF_RX_MODE=polling`, `UPF_PMD_MGMT=off` (default) | always 100% | always ~100% | follows load | **busy-loop fraction** |
| polling + `UPF_PMD_MGMT=on` (MWAITX on the mlx5 CQ) | always 100% (MWAITX counts as running) | follows load (core sleeps in C1 while the queue is empty) | follows load | **hardware C0** |
| `UPF_RX_MODE=adaptive` or `interrupt` | follows load | follows load | follows load | **hardware C0**; a plain Resource CPU HPA also works (4.6) |

The pod exports `upf_c0_hw_valid` (1 when rx-mode is not polling, or when
pmd-mgmt is on). The recording rules pick hardware C0 for such pods and the
busy-loop fraction otherwise, per pod.

### 4.2 Definitions (one per-vCPU number for both rules)

* **Hardware C0** (`upf-cstate-exporter`, node DaemonSet): per exclusive CPU,
  C0% = ΔMPERF / ΔTSC (MSR `0xE7` / `0x10`, which count only in C0 on AMD and
  Intel). The fallback is `cpuidle`: 100 − Σ residency of states ≥ 1 / wall
  (`state0` is POLL, which is C0). CPUs are mapped to pods through the kubelet's
  `cpu_manager_state` and the API. The exporter emits
  `upf_vcpu_c0_seconds_total{namespace,pod,container,cpu,source}`.
* **Busy-loop fraction** (`upf_ctl_api.py`, per VPP worker thread and its CPU):
  clocks spent in non-input graph nodes divided by all node clocks, from the
  stats segment `/sys/node/clocks` (vpp_papi). If vpp_papi is missing, it is
  rebuilt from `show runtime`. Empty polls of `dpdk-input` / `virtio-input` are
  idle time; everything else a worker runs is packet work. Exported as
  `upf_worker_{busy_,}clocks_total{thread,cpu}`.
* **Per-vCPU C0** `upf:vcpu_c0:percent` is the selected source. **Pod CPU
  utilisation** `upf:pod_cpu_util:percent` is the average over the pod's
  vCPUs. **Pod max-vCPU C0** `upf:pod_c0_max_vcpu:percent` is the maximum over
  them.

With hardware C0, "all vCPUs" includes the VPP main core. With the busy-loop
source it covers the worker vCPUs (the main thread is not a poll loop).

### 4.3 Aggregation and why it is computed in Prometheus

HPA `Pods` and `Resource` metrics are **averages over pods**. "Any pod above
60%" and "every vCPU of every pod below 1%" cannot be expressed that way:
with one hot pod at 75% and three idle pods, the average is 19% and an average
HPA would never scale out (the PoC shows exactly this). So the decision is
computed in Prometheus (`metrics/upf-scaling-rules.yaml`):

```
upf:cpu_util_max_pod:percent = max by (namespace, app) (upf:pod_cpu_util:percent    and upf_draining == 0)
upf:c0_max_all_vcpus:percent = max by (namespace, app) (upf:pod_c0_max_vcpu:percent and upf_draining == 0)
upf:scaling_signal =
    clamp_min(cpu_util_max_pod / 60, 1.15)   if cpu_util_max_pod > 60    # scale out
    0                                        if c0_max_all_vcpus < 1     # scale in
    1                                        otherwise                    # hold
```

The signal reaches the HPA as one **External** metric (`upf_scaling_signal`,
Prometheus Adapter external rule, `selector: app=upf-hpa`, `target.type:
Value`, `value: "1"`). For External/Value the HPA computes `desired =
ceil(signal × readyPods)` with a 10% tolerance:

* **Signal ≥ 1.15:** at least one more pod. 1.15 keeps it outside the
  tolerance. The `scaleUp` policy limits this to +1 pod per 60s, and a pod that
  is not yet Ready does not count, which damps overshoot.
* **Signal 0:** desired = 0, which is clamped to `minReplicas`. The `scaleDown`
  stabilization (300s) uses the highest recommendation of the window, so scale-in
  starts only after C0 has been below 1% everywhere for 300s. Then the policy
  removes 1 pod per 300s, one drain at a time.
* **Signal 1:** within tolerance, so the HPA holds.

**Why External and not Object or KEDA.** An Object metric would need a
Kubernetes object to attach to (for example the Service), with the same
adapter work. External with a label selector is the direct fit for a
namespace-level Prometheus series. KEDA's prometheus trigger (`metricType:
Value`, threshold 1) is provided as `alternatives/keda-scaledobject.yaml`. It
queries the same `upf:scaling_signal`, because a bare `max(...) > 60` trigger
cannot express the all-vCPU scale-in condition or the hold band.

**Why max across pods, and the all-vCPU minimum.** Scale-out reacts to the
hottest pod because a UPF pod that saturates drops packets of its own
sessions, whatever the others do. Scale-in requires every vCPU of every pod to
be idle, as requested. Draining pods are excluded from both, since they take
no new sessions and are leaving.

### 4.4 Thresholds in one place, and anti-flap

`upf:scale_out_cpu_util_threshold:percent = vector(60)` and
`upf:scale_in_c0_threshold:percent = vector(1)` are the only definitions. The
HPA, KEDA, adapter, dashboards and demo read the derived series. Flapping is
avoided by:

1. **The band.** Scale-in needs C0 below 1% on every vCPU, which is effectively an
   idle deployment. Removing a pod from an idle deployment cannot push any pod
   above 60%. Adding a pod never makes another pod hotter.
2. **Asymmetric windows.** Scale-up waits 60s and adds 1 pod per 60s;
   scale-down waits 300s and removes 1 pod per 300s.
3. **Readiness.** Only Ready pods count in `desired = ceil(signal × readyPods)`,
   so a starting pod does not trigger a second scale-out.

Consequence: under any steady traffic above 1% C0 on some vCPU, the
deployment never scales in. It returns to `minReplicas` only when nearly idle
(open question 4).

### 4.5 Secondary metrics

PPS (`upf_rx_packets_per_second`), sessions (`upf_active_sessions`) and
rx-miss (`upf_rx_miss_per_second`) are still exported through the adapter and
are listed, commented out, in `upf-hpa.yaml`. When enabled, the HPA takes the
maximum recommendation across metrics. They are pod averages, so they only add
capacity-based scale-out on top of the CPU rule.

### 4.6 Resource-metric CPU HPA (adaptive or interrupt rx-mode)

`alternatives/upf-hpa-resource-cpu.yaml` is a plain `ContainerResource` CPU
HPA (`averageUtilization: 60`, container `upf-dp`, metrics-server only). It
is valid only with `UPF_RX_MODE=adaptive|interrupt`, where idle workers block
in epoll and cgroup CPU follows load. `pmd-mgmt monitor` does not make cgroup
CPU meaningful, because MWAITX is running time to the kernel. Kubernetes
averages it across pods, so it implements "average above 60%" rather than
"any pod above 60%" and "all vCPUs below 1%". Use it where Prometheus is not
available. The PoC runs an interrupt-mode `pmd-app-irq` with this HPA type
(section 12).

## 5. Metrics

| Series | Source (scraped on eth0 or the node) | Use |
|---|---|---|
| `upf_worker_busy_clocks_total`, `upf_worker_clocks_total` `{thread,cpu}` | ctl API, VPP stats segment | busy-loop C0 |
| `upf_vcpu_c0_seconds_total{cpu,source=msr\|cpuidle}` | upf-cstate-exporter DaemonSet (:9809) | hardware C0 |
| `upf_rx_mode_polling`, `upf_pmd_mgmt_monitor`, `upf_c0_hw_valid` | ctl API | C0 source selection |
| `upf_active_sessions`, `upf_draining`, `upf_ready` | ctl API | drain, exclusion, secondary metric |
| `_if_rx_packets`, `_if_rx_miss_packets`, `_if_drops` for `n4`, `n6`, `tap3` | `vpp_prometheus_export` sidecar (:9103) | PPS, saturation. On mlx5, rx-miss = DPDK `imissed` = `out_of_buffer` of the PMD's queues |
| `upf_n3_kernel_{packets,bytes,dropped}_total{ifname=n3-net\|vpp-n3}` | ctl API (sysfs) | N3 tap path, kernel side |
| `upf_vf_ethtool_total{ifname,stat}` (`rx/tx_vport_*`, `rx_out_of_buffer`, ...) | ctl API (`ethtool -S` on the VF netdev) | VF view including DPDK traffic (vport counters) |
| `upf_vf_rdma_out_of_buffer_total{ifname,rdma}` | ctl API (`/sys/.../infiniband/<dev>/ports/1/hw_counters`) | cross-check of verbs-queue drops |
| `sriov_vf_*` | sriov-network-metrics-exporter (PF side) | hardware view if VPP stats are wedged |

## 6. Zero-drop scale-out

1. **Pre-provisioned VF pool:** 8 VFs per PF, created when the policy is
   applied, so scale-out never waits for VF creation.
2. **CPUs, hugepages, NUMA:** static CPU manager, single-numa-node topology,
   static memory manager, 1G pages on the NIC's node. The pod is Guaranteed
   and stays Pending rather than overcommitting.
3. **Readiness** (`upf_ready.sh`): not draining; CLI answers; N4/N6 VFs still
   on `mlx5_core` with their RDMA device; `n4`, `n6` and `tap3` exist and are
   admin and link up; `tap3` holds the replica's N3 address; the `n3-net` ↔
   `vpp-n3` tc redirect is in place; the buffer pool is populated; all workers
   run; optionally a PFCP association exists. A `startupProbe` allows 5 minutes.
4. **New sessions only:** a new replica registers its own N4 and N3
   addresses. The SMF starts selecting it for new PDU sessions. Existing
   sessions stay where their PFCP state is.

## 7. Zero-drop scale-in

1. The HPA (signal 0 for 300s) removes 1 pod per 300s.
2. `preStop` → `POST /drain?wait=true` on the control API: readiness goes to
   503, and the `drain.d` hooks withdraw new-session attraction (NRF status,
   BGP withdraw of the new-session prefix). The hooks keep the replica's N3
   address, N3 macvlan and tap, the N4 association and the N6/UE-pool routes,
   which in-flight sessions need. The call then waits until `show upf session`
   reports 0 or `UPF_DRAIN_TIMEOUT` (600s) expires.
3. Workers keep polling until preStop returns.
   `terminationGracePeriodSeconds: 720` covers the drain plus VPP shutdown.
   Then the VF pair, CPUs and hugepages return to the pool, and whereabouts
   frees the addresses.
4. The draining pod is excluded from the scaling signal.

## 8. Upstream steering for a UPF

Flows are bound to PFCP session state on one replica, so generic ECMP/Maglev
steering does not apply:

* **N3:** each replica has its own N3 address (macvlan + tap). The gNB sends
  to the F-TEID address from the session, which is always the owning replica. An
  anycast N3 behind ECMP would hash a gNB's tunnels onto arbitrary replicas
  and needs a TEID-aware LB, so it is not used.
* **N4:** per-replica PFCP endpoint on the N4 VF. The SMF learns replicas via
  the NRF or static configuration and **selects the UPF for new sessions**.
* **N6:** each replica needs its own UE IP pool, routed to its N6 address
  (BGP from the pod or node, or static routes). On drain, keep the pool route
  until the sessions are gone.

The PoC models the SMF with an EndpointSlice-driven steering layer: rendezvous
hashing (`--steer hash`) or pinning to the oldest pod (`--steer pin`, used to
create a hot spot), with existing sessions always pinned.

## 9. Artifacts

### Production reference (`core-upg-vpp/`)

| File | Purpose |
|---|---|
| `manifests/hpa-sriov/sriov/sriov-node-policy-cx7.yaml` | CX-7 `SriovNetworkNodePolicy` for N4/N6: netdevice + isRdma, 15b3/1021, legacy eSwitch, 8 VFs, MTU 9000 |
| `manifests/hpa-sriov/sriov/sriov-networks.yaml` | `SriovNetwork` n4/n6: trust on, spoofChk off, linkState enable, whereabouts |
| `manifests/hpa-sriov/sriov/sriov-pool-config.yaml` | `SriovNetworkPoolConfig`: RDMA exclusive mode, maxUnavailable 1 |
| `manifests/hpa-sriov/sriov/network-attachment-definitions.yaml` | `n3-macvlan` NAD (N3 tap path), plus n4/n6 NADs for the standalone device plugin |
| `manifests/hpa-sriov/sriov/sriovdp-configmap.yaml` | Standalone SR-IOV device plugin ConfigMap for CX-7 N4/N6 (`mlx5_core` + `isRdma: true`) |
| `manifests/hpa-sriov/node-tuning/kubelet-config.yaml` | CPU, topology and memory manager; kernel cmdline; NUMA-local hugepages; C-state requirements |
| `manifests/hpa-sriov/upf-hpa-deployment.yaml` | `Deployment/upf-hpa`, headless `Service/upf-hpa`, `ServiceAccount`/RBAC (`pod-deletion-cost`), n3/n4/n6 attachments, N4/N6 VF resources only, probes, preStop, exporter sidecar, PDB |
| `manifests/hpa-sriov/upf-hpa.yaml` | HPA on the External `upf_scaling_signal` (target 1), min 2 / max 14, scaleUp 60s +1/60s, scaleDown 300s −1/300s |
| `manifests/hpa-sriov/metrics/upf-scaling-rules.yaml` | **The 60% / 1% thresholds** and the C0 / signal recording rules (Prometheus Helm values) |
| `manifests/hpa-sriov/metrics/upf-scaling-rules.test.yaml` | promtool unit tests: busy-loop hot pod, hardware C0 vs. polling, pmd-mgmt scale-out, hold band, draining exclusion, clamp_min |
| `manifests/hpa-sriov/metrics/upf-cstate-exporter.yaml` | Per-vCPU hardware C0 DaemonSet (`SOURCE=auto`: MSR MPERF/TSC with automatic cpuidle fallback) |
| `manifests/hpa-sriov/metrics/prometheus-adapter-rules.yaml` | External rules (signal) and custom rules (utilisation, PPS, sessions) |
| `manifests/hpa-sriov/metrics/prometheus-scrape-config.yaml` | Scrape jobs: VPP exporter, SR-IOV exporter, C-state exporter |
| `manifests/hpa-sriov/metrics/sriov-metrics-exporter.yaml` | SR-IOV Network Metrics Exporter DaemonSet |
| `manifests/hpa-sriov/alternatives/keda-scaledobject.yaml` | KEDA on the same signal (metricType Value, threshold 1) |
| `manifests/hpa-sriov/alternatives/upf-hpa-resource-cpu.yaml` | ContainerResource CPU HPA for adaptive/interrupt rx-mode |
| `manifests/hpa-sriov/alternatives/sriov-node-policy-vfio-pci.yaml` | vfio-pci pool for non-mlx5 NICs only |
| `scripts/k8s-lifecycle/upf_entrypoint.sh` | VF + mlx5/RDMA checks, addresses from network-status, per-pod `UPF_NODE_ID`, CPU split, N3 tc wiring, VPP start |
| `scripts/k8s-lifecycle/upf_k8s_vpp_conf.sh` | startup.conf + CLI for N3 tap / N4+N6 mlx5, rx-mode, pmd-mgmt, per-node counters |
| `scripts/k8s-lifecycle/upf_ready.sh` | Readiness gate (section 6), including bidirectional N3 `tc mirred` check |
| `scripts/k8s-lifecycle/upf_ctl_api.py` | `/readyz`, `/drain`, `/metrics` (busy clocks, rx-mode, N3 tap and VF counters), `pod-deletion-cost` annotation updates |
| `scripts/k8s-lifecycle/upf_prestop_drain.sh`, `drain.d/10-upstream-deregister.sh` | preStop drain and upstream deregistration hooks |
| `scripts/hpa-demo/` | Runnable Kubernetes demo (`demo.sh`) deploying the actual `core-upg-vpp` HPA stack, Prometheus rules, Adapter, and `k8s-lifecycle` scripts on kind or an existing cluster |

### Production rollout order

1. Firmware (`mlxconfig`), kernel cmdline, NUMA-local hugepages, `modprobe msr`,
   kubelet config, label `node-role.kubernetes.io/upf=`.
2. Whereabouts, then SR-IOV operator with `sriov-pool-config.yaml`,
   `sriov-node-policy-cx7.yaml` and `sriov-networks.yaml`, plus the
   `n3-macvlan` NAD. With the standalone device plugin, apply all of
   `network-attachment-definitions.yaml` instead and set `UPF_N4/N6_RESOURCE`
   to `intel.com/...`.
3. Rebuild the UPF image with `scripts/k8s-lifecycle/`, rdma-core, `ethtool`,
   `iproute2`/`tc`, and VPP's `vpp_papi`. Tag it `v1.7`.
4. Prometheus with `prometheus-scrape-config.yaml` and `upf-scaling-rules.yaml`,
   then the Adapter, `upf-cstate-exporter.yaml` and `sriov-metrics-exporter.yaml`.
5. `upf-hpa-deployment.yaml`. Check `/readyz`, `upf:vcpu_c0:percent` and
   `kubectl get --raw /apis/external.metrics.k8s.io/v1beta1/namespaces/upf/upf_scaling_signal?labelSelector=app%3Dupf-hpa`.
   Then apply `upf-hpa.yaml` (or KEDA).

## 10. Validation

`poc/hpa-dpdk/validate.sh` (`make -C poc/hpa-dpdk validate`) runs:

* `kubeconform -strict` (Kubernetes 1.33) on all manifests. The SR-IOV operator
  CRD schemas (node policy, network, pool config) are generated from upstream
  with `additionalProperties: false`, which catches misspelled CX-7 fields.
* `helm template` for every Prometheus and Adapter values file, including the
  scaling rules.
* `promtool check rules` and `promtool test rules` on the PoC and production
  rules. The scenarios cover: hot pod next to an idle pod (signal 1.25 while the
  average is 37.5%), just-above-60 clamped to 1.15, the hold band, all-vCPU <1%
  giving 0, a draining hot pod excluded, interrupt-mode C0, hardware C0
  preferred when valid, hardware C0 ignored for polling, and pmd-mgmt scale-out.
* `bash -n` and Python parsing of the lifecycle scripts and the C-state exporter.
* `kubectl apply --dry-run=client` for the built-in kinds.

## 11. Assumptions

1. Each HPA replica is its own UPF node (own N3/N4/N6 address, node-id, UE
   pool), and the SMF selects among them.
2. The N3 macvlan parent is the N4-side PF `ens6f0np0` (N3 and N4 share a
   port; N6 is on `ens6f1np1`). Address ranges are placeholders in the repo's
   subnets.
3. SR-IOV operator default resource prefix `openshift.io`. The standalone
   device plugin uses `intel.com`.
4. `show upf session` prints one `CP F-SEID` line per session (UPG-VPP 1.13.1).
5. `vpp_prometheus_export` names counters `_if_rx_packets`, and so on.
6. vpp_papi `VPPStats` returns `/sys/node/clocks` as `[thread][node]` (VPP
   22.10). Otherwise the `show runtime` fallback is used.
7. MPERF counts only in C0 on the EPYC generation used, and a core waiting in
   MWAITX on the mlx5 CQ is in C1 (open question 5).
8. Kubernetes ≥ 1.30 (`ContainerResource` HPA GA).

## 12. Runnable PoC on kind or an existing cluster (`poc/hpa-dpdk/`)

The PoC needs no SR-IOV hardware, so it reproduces the lifecycle and
the scaling rule with components that run anywhere: on a throw-away kind
cluster, or on an existing Kubernetes cluster.

| Production | PoC |
|---|---|
| VPP workers polling n4/n6 VFs and tap3 | `pmd-app`: 2 worker threads per pod (`LockOSThread`) busy-polling non-blocking UDP sockets (`SO_REUSEPORT` ≈ RSS queues). The pod's cgroup CPU sits at its 1-core limit at any load |
| Per-packet GTP-U/PDR cost | `WORK_PER_PACKET=200µs` of thread CPU per packet |
| Busy-loop fraction / C0 per worker vCPU | per thread: packet-work CPU (`CLOCK_THREAD_CPUTIME_ID`) / thread CPU (`/proc/self/task/<tid>/schedstat`) → `pmd_worker_busy_seconds_total`, `pmd_worker_cpu_seconds_total{queue}` |
| rx-mode interrupt + Resource CPU HPA | `pmd-app-irq`: `RX_MODE=interrupt` (blocking recv), C0 = thread CPU / wall, HPA `type: Resource` CPU 60% |
| `upf:*` recording rules, External signal | identical `pmd:*` rules in `monitoring/prometheus-values.yaml`, adapter external rule, HPA External `pmd_scaling_signal` target 1, min 2 / max 4, scaleUp 15s +1/30s, scaleDown 300s −1/30s |
| EAL init → VF bind → mempool → workers | the same four phases gate `/readyz` |
| PFCP sessions, drain API, preStop | sessions keyed by ID, `POST /drain?wait=true`, preStop drain, `pod-deletion-cost` = sessions |
| VF pool | extended resource `poc.dpdk.io/vf: 4` |
| SMF steering | `trafficgen`: EndpointSlice watch; `--steer hash` (rendezvous) or `--steer pin` (all new sessions to the oldest Ready pod); sessions pinned |

**Gap, N3 tap.** The PoC does not model the N3 tap path or the N4/N6 split.
All PoC traffic is UDP on the pod's `eth0`. A tap in kind would need
NET_ADMIN and a VPP-like consumer, and would not change the scaling or drain
behaviour shown, so it was left out to keep the demo stable. The tap
plumbing is exercised only by the production scripts (open question 9).

### Run it

Prerequisites: Docker, kind ≥ 0.29, kubectl, helm, jq, and about 6 free CPUs.

```bash
cd poc/hpa-dpdk
make demo                      # = ./demo.sh all (~20 min)
SCALE_DOWN_WINDOW=60 make demo # faster scale-in for iteration
make validate                  # schema checks + promtool rule tests
make clean                     # delete the kind cluster
```

Phases:

* **Part 1.** A cgroup-CPU HPA on real `dpdk-testpmd` scales 1 → 4 at 0 PPS.
* **Part 2a.** Readiness gating through the four init phases.
* **Part 2b, idle.** The polling `pmd-app` pods sit at their 1-core CPU limit,
  but per-vCPU C0 is about 0%, so the signal is 0 and the HPA holds the floor of 2. The
  interrupt-mode `pmd-app-irq` uses about 1m CPU, and its plain Resource CPU HPA
  stays at 1.
* **Part 2c, hot spot.** 60 sessions × 60 pps are pinned to one pod (about 73% C0)
  while the other pods idle. The average stays below 60%, but the max is above
  60%, so the HPA scales out to 4.
* **Part 2d, spread.** New sessions are hashed over all pods. Utilisation
  falls into the 1–60% band, and replicas hold.
* **Part 2e, drop.** 4 sessions × 1 pps. C0 falls below 1% on every vCPU, the
  signal goes to 0, and after 300s the HPA removes 1 pod per 30s down to 2.
  Each victim drains with zero loss.

### Run it on an existing cluster

Set `KUBE_CONTEXT` and `demo.sh` deploys to that cluster instead of creating
kind. Nothing outside the `hpa-poc` namespace, the monitoring namespace and one
node-status patch is changed. The full variable list and notes are in
[`poc/hpa-dpdk/README.md`](../poc/hpa-dpdk/README.md).

```bash
cd poc/hpa-dpdk
export KUBE_CONTEXT=<context>
export REGISTRY=registry.example.com/hpa-poc   # build and push; PLATFORM=linux/amd64 if the build host differs
./demo.sh preflight                            # read-only checks
./demo.sh all                                  # setup + part 1 + part 2
./demo.sh teardown                             # TEARDOWN_MONITORING=1 / TEARDOWN_METRICS_SERVER=1 remove add-ons
```

What differs from kind:

* **Images** are built, tagged `<REGISTRY>/hpa-dpdk-app` and `<REGISTRY>/testpmd`, pushed, and pulled with
  `imagePullPolicy: Always`. `SKIP_IMAGE_BUILD=1` uses images already on the nodes.
* **Metrics APIs.** metrics-server is reused if `metrics.k8s.io` is already served. The Prometheus Adapter
  is refused if KEDA or another adapter already serves `custom.metrics.k8s.io` or
  `external.metrics.k8s.io` (`ALLOW_METRICS_API_TAKEOVER=1` overrides).
* **VF pool.** The finite `poc.dpdk.io/vf` resource is patched onto one worker node (`VF_NODE`).
  `ADVERTISE_VF=0` with `VF_RESOURCE=<real resource>` uses a real device-plugin pool instead.
* **Capacity.** One node needs about 6 free CPUs, because part 2 scales to 4 pods that each
  pin 1 CPU, next to Prometheus and the traffic generator.
* `./demo.sh render` prints the manifests with the chosen images and resource name, and
  `validate.sh` checks them with kubeconform.

### Recorded runs

Run on kind: `poc/hpa-dpdk/evidence/run-20261214T120759Z/`. Run through the existing-cluster path
(registry images, namespace and add-ons torn down first): `poc/hpa-dpdk/evidence/run-20261215T051338Z/`.

### Recorded run on kind (`poc/hpa-dpdk/evidence/run-20261214T120759Z/`)

Recorded on 14 Dec 2026, 17:38–17:52 IST. Both parts passed.

| Phase | Result |
| --- | --- |
| Part 1, CPU HPA on testpmd | Scaled 1 → 4 replicas while forwarding 0 PPS |
| 2b, idle | Polling pods use 1000m cgroup CPU each, but useful utilisation and C0 are 0%, so the signal is 0 and replicas hold at 2. The interrupt-mode pod uses 1m CPU, and its Resource CPU HPA (0% of 60%) stays at 1 |
| 2c, hot spot | One pod at 73.93% while the average is 36.97%. First scale-out came 43s after the hot spot started, and 2 → 4 took 96s |
| 2d, spread | Replicas held at 4 → 4 (inside the 1–60% band) |
| 2e, drop | C0 fell below 1% on every vCPU 80s after the drop. The first scale-in came 296s later, then 4 → 3 → 2 at a 30s interval |
| Drain | 2 pods drained (23.6s and 0s). 858,681 packets sent and acked, 0 lost, 0 sessions rejected, 0 force-closed |

### Recorded run through the existing-cluster path (`poc/hpa-dpdk/evidence/run-20261215T051338Z/`)

Recorded on 15 Dec 2026, 10:43–11:00 IST. The same kind cluster was addressed as an existing cluster
(`KUBE_CONTEXT=kind-hpa-dpdk`). `demo.sh teardown` with `TEARDOWN_MONITORING=1` ran first and removed
`hpa-poc`, both Helm releases, the monitoring namespace and the VF pool patch. `demo.sh all` then
rebuilt and pushed the images to a local registry (`REGISTRY=localhost:5001/hpa-poc`), reinstalled Prometheus and the
Adapter, re-advertised the pool, and ran both parts. The node pulled the images from the
registry. metrics-server was reused. Both parts passed.

| Phase | Result |
| --- | --- |
| Part 1, CPU HPA on testpmd | Scaled 1 → 4 replicas while forwarding 0 PPS |
| 2b, idle | Held at 2; interrupt-mode pod stayed at 1 |
| 2c, hot spot | One pod at 73.87% while the average was 36.94%. First scale-out 43s after the hot spot started, and 2 → 4 took 96s |
| 2d, spread | Held at 4 → 4 |
| 2e, drop | C0 below 1% on every vCPU after 76s. First scale-in 297s later, then 4 → 3 → 2 |
| Drain | 2 pods drained. 0 packets lost, 0 sessions rejected, 0 force-closed |

This proves the deployment path (registry images, add-on detection, namespace-scoped changes, teardown) on a cluster
addressed by context. It was not run on a multi-node or kubeadm cluster, so node sizing, the Adapter takeover guard against a real
KEDA install, and a CNI other than kind's remain to be confirmed on the target cluster.

`hpa-dpdk-demo.png` in each run directory plots cgroup CPU, useful
utilisation (with the 60% line), max-vCPU C0 (log scale, with the 1% line),
PPS, the signal and desired replicas, and pod counts and loss.

### Troubleshooting kind on cloud VMs

* `kube-proxy` logs `Extension statistic revision 0 not supported`: the kernel
  lacks `xt_statistic`, so `kind-cluster.yaml` uses `kubeProxyMode: nftables`.
* Pods stuck in `ImagePullBackOff`: an `iptables-legacy` FORWARD policy of DROP
  blocks the kind bridge. Run `sudo iptables-legacy -P FORWARD ACCEPT`.

## Open questions

1. **N3 on a tap vs. N4 on a VF.** The repo's bare-metal layout is the
   opposite (N3/N6 on DPDK VFs, N4 on a tap). A tap caps N3, the GTP-U
   bulk path, at roughly 1–3 Mpps per queue, while a whole VF serves PFCP,
   which is a few kpps. Is the N3-tap / N4-VF layout final, or should N3 move
   back to a VF (or N4 to the tap)?
2. **N3 attachment.** Is a macvlan on the N4-side PF (`ens6f0np0`) right, or
   does N3 arrive on another port or VLAN? It needs whereabouts (or a
   per-replica static pool) cluster-wide.
3. **Who steers new sessions?** Which SMF/NRF selects among UPF replicas, and
   does it support graceful UPF release? How are UE pools assigned and routed
   per replica (BGP speaker)?
4. **Scale-in only at near-idle.** With C0 below 1% on all vCPUs of all pods, a
   deployment scaled out at peak returns to `minReplicas` only when nearly
   idle. Is that intended, or should scale-in use a higher threshold or a
   pod-local rule?
5. **Hardware C0 validity.** On the target EPYC, does a core in MWAITX on the
   mlx5 CQ stop MPERF (C1)? Is `msr` loadable on the nodes, and does the
   `power.amdepyc.com/performance` profile keep C1/C2 enabled?
6. **"Pod CPU utilisation".** Scale-out uses the average over the pod's vCPUs.
   Should one hot worker (RSS imbalance) already count, meaning the max vCPU?
   This is a one-line change in the rules.
7. **Reading of "any pod".** Implemented as any pod of the `upf-hpa`
   deployment (excluding draining pods). An alternative reading is any pod
   other than the one being considered for removal, or per node or per UE
   pool. Please confirm.
8. **Hot-pod hazard.** With pinned sessions, scaling out does not cool the
   hot pod until its sessions end, so the signal stays high and the HPA keeps
   adding pods up to `maxReplicas` (the PoC hot spot shows this). Is that
   acceptable, or should the SMF move new sessions away first, with a
   longer scale-up window?
9. **Image contents.** Does the UPF image ship `vpp_papi`, rdma-core runtime
   libraries, `ethtool` and `tc`? Should the N3 tap path be exercised on
   hardware before rollout, given the PoC does not cover it?
10. **Drain budget.** PDU sessions can live for hours. Should the UPF wait for
    `UPF_DRAIN_TIMEOUT` (600s) and drop the rest, or should the SMF release or
    relocate them?
11. **Calibration.** At what per-pod zero-loss rate does a 16-core pod reach
    60% busy, with N3 on the tap?
