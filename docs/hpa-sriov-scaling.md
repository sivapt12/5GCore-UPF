# Horizontal autoscaling for the VPP/DPDK UPF on SR-IOV

This document adapts a generic "HPA for DPDK applications" design to this
repository's UPF, describes the production reference manifests under
`core-upg-vpp/manifests/hpa-sriov/`, and explains the runnable kind PoC under
`poc/hpa-dpdk/`. Where the repository does not answer a question, the
assumption is stated explicitly and listed under [Open questions](#open-questions).

## 1. What the repository has today

| Area | Finding | Evidence |
|---|---|---|
| Data-plane framework | FD.io **VPP 22.10** (`stable/2210`) with Travelping **UPG-VPP v1.13.1** (`upf_plugin.so`), DPDK 22.07 built by VPP, AMD EPYC patches (PMD power-monitor, multiarch, `empty-polls`) | `core-upg-vpp/build/Dockerfile`, `patches/` |
| NIC / VF driver | Mellanox ConnectX VFs (`15b3:101e`) on PFs `ens6f0np0` (N3) and `ens6f1np1` (N6), driven by the **mlx5 bifurcated PMD**. VPP patch 0003 skips UIO/VFIO binding for ConnectX. | `manifests/configMap.yaml`, `patches/vpp/0003-*` |
| SR-IOV plumbing | Standalone SR-IOV device plugin (DaemonSet + ConfigMap), resources `intel.com/mlx_vf_n3_dpdk` / `intel.com/mlx_vf_n6_dpdk`, Multus NADs `sriov-n3-net` / `sriov-n6-net` (host-local IPAM) | `manifests/sriovdp-daemonset.yaml`, `manifests/sriov-crd.yaml` |
| Deployment | Plain manifests (no Helm/kustomize). `Deployment/upf`, 14 replicas, Guaranteed QoS: 16 CPUs, 4Gi 1G-hugepages, `power.amdepyc.com/performance: 16`, 1 N3 VF + 1 N6 VF, privileged | `manifests/upf_deployment.yaml` |
| Process lifecycle | The container **sleeps**; VPP is started out-of-band by `k8s_upf_runner.py` → `k8s_pod_app_launcher.py` → `kubectl exec launch_upf.sh`, which reads exclusive CPUs from the Kubernetes Power Manager `powernodes` CRD and PCI addresses from `kubectl describe` | `scripts/k8sctrl/` |
| Control API | None over the network. VPP CLI socket `/run/vpp/cli<N>.sock` and binary API only; PFCP (N4) via a `tap` interface | `scripts/vpp/` |
| Metrics | `dpdk { telemetry }` enabled; `containerPort: 9103` declared but nothing listens on it; no exporter or Prometheus config | `scripts/vpp/generate_vpp_conf.sh`, `manifests/upf_deployment.yaml` |
| Upstream traffic | **No LB/BGP/ECMP layer.** TRex sends GTP-U straight to static per-VF MACs; every pod gets the same N3/N4/N6 addresses (`192.168.72.201`, `192.168.70.201`, `192.168.73.201`) and static neighbours; a PFCP simulator creates sessions per pod | `scripts/trex/`, `scripts/vpp/vpp_upf_config.sh`, `scripts/pfcp_sim/` |

Three things in the current setup block HPA:

1. **HPA-created replicas never start VPP.** The external launcher only runs
   when someone invokes it, and it assigns per-pod indices up front.
2. **All replicas share one identity** (N3/N4 IP, node-id). Scale-out needs
   distinct, routable identities per replica (or a TEID-aware steering
   layer), see section 6.
3. **No network-visible metrics or control API** to drive the HPA or the drain.

## 2. Target architecture

```
                    ┌───────────── Prometheus ◄── scrape eth0 :8080 (ctl API: sessions, ready, draining)
                    │                ▲  ▲       scrape eth0 :9103 (vpp_prometheus_export: if rx/tx/rx-miss)
                    │                │  └────── scrape host :9808 (SR-IOV metrics exporter: VF counters from PF)
                    ▼                │
          Prometheus Adapter ── custom.metrics.k8s.io ──► HPA (autoscaling/v2, PPS / sessions / rx-miss)
                                                            │ scale
   SMF / NRF / steering layer                               ▼
   (selects UPF for NEW sessions)          Deployment upf-hpa (1 pod = 1 UPF instance)
          │  PFCP (N4)                     ┌──────────────────────────────────────────────┐
          └───────────────────────────────►│ eth0  (cluster CNI): ctl API, metrics, N4     │
   gNB ── N3 GTP-U ── ToR ── VF ──────────►│ n3-net (SR-IOV VF, mlx5 PMD) ─┐ VPP workers   │
   DN  ── N6 ─────── ToR ── VF ──────────►│ n6-net (SR-IOV VF, mlx5 PMD) ─┘ on isolated   │
                                           │ readinessProbe: upf_ready.sh   CPUs + 1G HP  │
                                           │ preStop: POST /drain (eth0)                   │
                                           └──────────────────────────────────────────────┘
```

* **Multus**: `eth0` is the cluster network (management, metrics, control API,
  PFCP via the existing tap/N4 path). `n3-net` / `n6-net` are the SR-IOV data
  plane (the generic design's `net1`; this UPF has two data interfaces).
* **Scaling trigger**: Prometheus Adapter (primary) or KEDA (alternative).
* **Steering**: whatever picks the UPF for a *new* PDU session. For a UPF that
  is the SMF (section 6); the PoC models it with consistent hashing.
* **Lifecycle**: readinessProbe gates on DPDK being able to forward; preStop
  drains through the control API.

## 3. Scaling signals (never CPU)

VPP workers poll their RX queues in a loop, so each worker core reads ~100%
busy at 0 PPS. With `pmd-mgmt monitor` (AMD power-monitor patches) the idle
worker waits in `MONITORX/MWAITX`, which saves power but still counts as
running CPU time for the cgroup. A CPU-utilisation HPA therefore scales to
`maxReplicas` on an idle cluster. The PoC demonstrates this with real
`dpdk-testpmd` (section 9).

| HPA metric (custom.metrics.k8s.io) | Source on eth0 | Meaning | Role |
|---|---|---|---|
| `upf_rx_packets_per_second` | `vpp_prometheus_export` `/if/rx` | PPS into VPP (N3 + N6) | primary capacity signal |
| `upf_active_sessions` | `upf_ctl_api.py` (`show upf session`) | installed PFCP sessions | memory and flow-table pressure, slow-moving |
| `upf_rx_miss_per_second` | `vpp_prometheus_export` `/if/rx-miss` (DPDK `imissed`) | RX ring overflow | early saturation and queue-depth signal |
| `sriov_vf_rx_packets_per_second` | SR-IOV Network Metrics Exporter (VF stats read from the PF) | hardware view of PPS per pod | cross-check, or a fallback if VPP stats are wedged |

`/sys/vector_rate_per_worker` (average vector size, 1 = idle, 256 = saturated)
is exported for dashboards. It works well as a queue-depth proxy but is
per-worker, so it is not used as an HPA input.

Targets are placeholders (`8M` PPS, `800` sessions per pod). Calibrate them at
about 70% of the per-pod zero-loss rate measured with `scripts/trex` for the
16-core pod shape.

## 4. Zero-drop scale-out

1. **Pre-provisioned VF pool.** `SriovNetworkNodePolicy` creates `numVfs: 16`
   per PF ahead of time, so scale-out never waits for VF creation or a node
   reboot. `maxReplicas` must not exceed the free VF pairs.
2. **Hugepages and isolated CPUs.** Use the kernel cmdline (`hugepages=`,
   `isolcpus`, `nohz_full`, `rcu_nocbs`) plus kubelet `cpuManagerPolicy: static`,
   `topologyManagerPolicy: single-numa-node` and `memoryManagerPolicy: Static`
   (`node-tuning/kubelet-config.yaml`). The pod is Guaranteed QoS, so the
   scheduler binds it only to a node that has a free VF pair, 4Gi of 1G pages
   and 16 exclusive cores on one NUMA node. Otherwise it stays Pending, which
   means the HPA cannot overcommit the data plane.
3. **Readiness gating.** `upf_ready.sh` passes only when all of these hold:
   the CLI socket answers (EAL init done), `n3`/`n6` exist as DPDK interfaces
   (VF bound by the PMD), both are admin and link up, the DPDK buffer pool is
   populated (mempool), all expected `vpp_wk_*` threads run, and optionally a
   PFCP association exists. A `startupProbe` allows 5 minutes for 1G page
   mapping.
4. **Steer only new flows.** A new replica gets traffic only once it is Ready,
   and only for new sessions. Existing sessions stay where their PFCP state
   lives.

## 5. Zero-drop scale-in

1. `scaleDown.stabilizationWindowSeconds: 300`, removing at most 1 pod per
   300s so that only one drain runs at a time.
2. `preStop` runs `upf_prestop_drain.sh`, which calls `POST http://$POD_IP:8080/drain?wait=true`
   on the control API (eth0). That call:
   * creates `/run/vpp/draining`, which makes readiness return 503;
   * runs the `drain.d/` hooks, which handle upstream deregistration (BGP
     withdraw of the new-session prefix, NRF status, LB health 503);
   * blocks until `show upf session` reports 0 sessions, or until
     `UPF_DRAIN_TIMEOUT` (600s) expires.
3. VPP workers keep polling the whole time, because SIGTERM is sent only after
   preStop returns. `terminationGracePeriodSeconds: 720` is larger than the
   drain timeout plus VPP shutdown.
4. After that, the entrypoint stops VPP and the container exits. The kubelet
   releases the VF pair, CPUs and hugepages back to the pool.
5. `controller.kubernetes.io/pod-deletion-cost` can be set to the session
   count so that the ReplicaSet removes the least-loaded pod. The PoC does
   this; the production control API could add it later (open question 7).

## 6. Upstream steering for a UPF: the important caveat

The generic design steers new flows with an external LB or ToR (BGP ECMP,
Maglev). For a UPF this works differently, because flows are bound to PFCP
session state on one specific UPF instance:

* **Uplink (N3).** The gNB sends GTP-U to the UPF N3 address that the SMF put
  in the F-TEID. If all replicas share one anycast N3 address behind ECMP, the
  outer 5-tuple hash (gNB IP, UPF IP, UDP 2152/2152) sends all of a gNB's
  tunnels to one replica, often a replica that holds none of those sessions.
  This only works with a GTP-U/TEID-aware steering layer (SmartNIC/DPU or
  P4 LB that maps TEID ranges to replicas) or with session replication.
* **Recommended model.** Each replica is its own UPF node: its own N3/N4
  address and node-id, registered with the SMF over PFCP (and the NRF). The
  **SMF selects the UPF for new PDU sessions**. Scale-out means a new
  association. Scale-in means the drain hook tells the SMF to stop selecting
  this UPF (NRF status change or PFCP association update/release preparation
  per TS 29.244) while existing sessions continue.
* **BGP.** Per-replica N3 /32s and UE-pool prefixes (N6 downlink) can be
  advertised by an in-pod or node BGP speaker. On drain, withdraw only what
  attracts *new* sessions. The routes for in-flight sessions (the replica's
  N3 /32 and its UE pool) must stay up until the drain completes, otherwise
  their packets are dropped.

The kind PoC models this with an EndpointSlice-driven steering layer:
rendezvous hashing for new sessions, existing sessions pinned. That is the
same contract an SMF or a TEID-aware LB must provide.

## 7. Artifacts

### Production reference (`core-upg-vpp/`)

| File | Purpose |
|---|---|
| `manifests/hpa-sriov/sriov/sriov-node-policy-mlx5.yaml` | `SriovNetworkNodePolicy` N3/N6 for the repo's ConnectX (`netdevice` + `isRdma`, 16 VFs per PF) |
| `manifests/hpa-sriov/sriov/sriov-node-policy-vfio-pci.yaml` | Same pool with `deviceType: vfio-pci` for Intel/Broadcom NICs (PF names are placeholders) |
| `manifests/hpa-sriov/sriov/sriov-networks.yaml` | `SriovNetwork` objects that render the `sriov-n3-net` / `sriov-n6-net` NADs in namespace `upf` |
| `manifests/hpa-sriov/sriov/network-attachment-definitions.yaml` | The same NADs for the existing standalone device-plugin setup |
| `manifests/hpa-sriov/node-tuning/kubelet-config.yaml` | Kubelet CPU, topology and memory manager settings, plus the kernel cmdline in comments |
| `manifests/hpa-sriov/upf-hpa-deployment.yaml` | `Deployment/upf-hpa` with self-start, probes, preStop, grace period, VPP exporter sidecar, and a PDB |
| `manifests/hpa-sriov/upf-hpa.yaml` | autoscaling/v2 HPA on PPS, sessions and rx-miss with scale-down stabilization of 300s |
| `manifests/hpa-sriov/metrics/prometheus-adapter-rules.yaml` | Adapter rules (Helm values) |
| `manifests/hpa-sriov/metrics/prometheus-scrape-config.yaml` | Extra scrape jobs for the VPP exporter and the SR-IOV exporter |
| `manifests/hpa-sriov/metrics/sriov-metrics-exporter.yaml` | SR-IOV Network Metrics Exporter DaemonSet |
| `manifests/hpa-sriov/alternatives/keda-scaledobject.yaml` | KEDA equivalent of the HPA plus the Adapter |
| `scripts/k8s-lifecycle/upf_entrypoint.sh` | In-pod launcher: `PCIDEVICE_*` env and cgroup cpuset feed the existing `generate_vpp_conf.sh` / `vpp_upf_config.sh`, then VPP starts |
| `scripts/k8s-lifecycle/upf_ready.sh` | Readiness gate |
| `scripts/k8s-lifecycle/upf_ctl_api.py` | Control API on eth0 (`/readyz`, `/drain`, `/undrain`, `/status`, `/metrics`) |
| `scripts/k8s-lifecycle/upf_prestop_drain.sh` | preStop hook |
| `scripts/k8s-lifecycle/drain.d/10-upstream-deregister.sh` | BGP withdraw and NRF hooks (environment-driven) |

The existing `manifests/upf_deployment.yaml` and the `k8sctrl` launcher are
unchanged and still serve the fixed-size benchmark setup.

### Production rollout order

1. Node prep: kernel cmdline, kubelet config, label `node-role.kubernetes.io/upf=`.
2. SR-IOV: either the operator with `sriov-node-policy-mlx5.yaml` and
   `sriov-networks.yaml` (set the operator's `resourcePrefix=intel.com` or
   rename the resources), or keep the device plugin and apply
   `network-attachment-definitions.yaml`.
3. Rebuild the UPF image so it contains `scripts/k8s-lifecycle/`, and tag it
   `v1.7` (the tag the manifest references).
4. Install Prometheus with `prometheus-scrape-config.yaml`, then the Adapter
   with `prometheus-adapter-rules.yaml`, then `sriov-metrics-exporter.yaml`.
5. Apply `upf-hpa-deployment.yaml`, check `/readyz` and the metrics, then apply
   `upf-hpa.yaml` (or the KEDA alternative).

## 8. Validation

`poc/hpa-dpdk/validate.sh` (`make -C poc/hpa-dpdk validate`) runs:

* `kubeconform -strict` against Kubernetes 1.33 schemas. SR-IOV operator CRD
  schemas are generated from the upstream CRDs with `additionalProperties:
  false`, and the NAD/KEDA schemas come from the CRDs catalog.
* `helm template` for each Prometheus and Adapter values file, piped into
  kubeconform.
* `bash -n` on the shell scripts and a parse check on the Python control API.
* `kubectl apply --dry-run=client` when a cluster is reachable.

## 9. Runnable PoC on kind (`poc/hpa-dpdk/`)

The cloud VM has no SR-IOV hardware, so the PoC reproduces the lifecycle with
components that run anywhere.

| Production | PoC |
|---|---|
| VPP/DPDK workers polling VFs | `pmd-app`: worker threads (`LockOSThread`) busy-poll non-blocking UDP sockets (`SO_REUSEPORT` ≈ RSS queues), about 6M empty polls/s at idle |
| EAL init → VF bind → mempool → workers | Same four phases. `/readyz` returns 503 with the pending phases until all complete |
| PFCP sessions | Sessions keyed by ID in each packet, closed by FIN or idle timeout |
| Control API on eth0 | `/readyz`, `/healthz`, `/status`, `POST /drain?wait=true`, `/metrics` on :8080 |
| VF pool | Extended resource `poc.dpdk.io/vf: 4` patched onto the node; each pod requests 1 |
| Prometheus Adapter metrics | `pmd_rx_packets_per_second`, `pmd_active_sessions` (plus `pmd_rx_queue_bytes`, a queue-depth analogue read from `/proc/net/udp`, and `pmd_idle_poll_ratio`) |
| SMF or TEID-aware LB steering | `trafficgen`: watches the EndpointSlice, rendezvous-hashes new sessions onto Ready pods, keeps existing sessions pinned, counts sent and acked packets per session |
| CPU-HPA anti-pattern | Real `dpdk-testpmd` (DPDK 23.11, `--no-huge --vdev=net_null0,no-rx=1`) |

### Run it

Prerequisites: Docker, kind ≥ 0.29, kubectl, helm, jq, and about 4 free CPUs.

```bash
cd poc/hpa-dpdk
make demo                      # = ./demo.sh all: setup + part1 + part2 (~15 min)
SCALE_DOWN_WINDOW=60 make demo # faster scale-in for iteration
make validate                  # schema checks only
make clean                     # delete the kind cluster
```

`demo.sh` writes everything to `poc/hpa-dpdk/evidence/run-<UTC timestamp>/`:
`demo.log` (console), `hpa-timeline.log` (replicas and metrics every 5s),
`pods/*.log` (every pmd-app and trafficgen pod, including pods that were
scaled in), `trafficgen-stats.json`, and `summary.env`.

What the run shows:

* **Part 1.** `testpmd-cpu` HPA reads `cpu: 100%/70%` with 0 RX PPS and scales
  1 → 4.
* **Part 2a.** Readiness gating: the pod is Ready only after all four init
  phases (about 7s).
* **Part 2b.** At idle, `pmd-app` uses about 500m (its full limit), but the
  HPA reads `0/800, 0/30` and stays at 1 replica.
* **Part 2c.** 120 sessions × 25 pps: the HPA scales to 4 (the VF pool size).
  New pods get only new sessions after they are Ready.
* **Part 2d.** The load drops to 8 sessions. After the stabilization window,
  the HPA removes 1 pod per 30s. Each victim logs `DRAIN: entering drain
  mode`, keeps serving its in-flight sessions until `DRAIN: complete`, then
  exits with `closed_forced=0`. `trafficgen` reports `lost=0` and
  `rejected_sessions=0`.

### Recorded run (`poc/hpa-dpdk/evidence/run-20261214T053422Z/`, 300s window)

| Check | Result |
|---|---|
| CPU HPA on testpmd, 0 RX packets (`RX-packets: 0`, `Rx-pps: 0`) | `cpu: 100%/70%`, rescaled 1 → 2 → 3 → 4 in about 2 minutes |
| pmd-app readiness | Pod started at 05:39:25Z and became Ready at 05:39:33Z, after `eal_init`, `vf_bind`, `mempool` and `workers` |
| pmd-app idle | 500m CPU (100% of its limit), HPA `0/800, 0/30`, 1 replica |
| Scale-out under 120 sessions × 25 pps | Scaled 1 → 3 → 4 in 42s (`pods metric pmd_active_sessions above target`) |
| Scale-in after the load drop at 05:42:01Z | First removal at 05:47:11Z (stabilization), then 3 → 2 → 1 at 30s intervals |
| Drains | 3 pods each entered drain mode with 2 sessions in flight and exited after 19s, 29.9s and 54.2s with `closed_forced=0` |
| Zero-drop | Generator: 434,211 packets sent, 434,211 acked, `lost=0`, `rejected_sessions=0`. Each pod: `seq_gaps=0`, RX queue drops 0 |

`hpa-dpdk-demo.png` in the run directory plots CPU, PPS and sessions per pod,
plus ready and draining pods, for the whole run.

### Troubleshooting kind on cloud VMs

* `kube-proxy` logs `Extension statistic revision 0 not supported`: the kernel
  lacks `xt_statistic`. `kind-cluster.yaml` therefore uses
  `kubeProxyMode: nftables`.
* Pods stuck in `ImagePullBackOff` with `i/o timeout` while the host can pull:
  an `iptables-legacy` FORWARD chain with policy DROP is blocking the kind
  bridge. Run `sudo iptables-legacy -P FORWARD ACCEPT`.

## Assumptions

1. Each HPA replica is a separate UPF instance with its own N3/N4 identity.
   The current shared `192.168.72.201` configuration in `vpp_upf_config.sh`
   must become per-pod (templated from an IPAM or pool) before production use.
2. Resource names stay `intel.com/mlx_vf_n{3,6}_dpdk`, which means the SR-IOV
   operator must run with `resourcePrefix=intel.com`.
3. The UPF image is rebuilt with `scripts/k8s-lifecycle/` and tagged `v1.7`.
4. `show upf session` prints one `CP F-SEID` line per session in UPG-VPP
   1.13.1 (configurable through `UPF_SESSION_REGEX`).
5. `vpp_prometheus_export` (VPP 22.10) accepts `port` and `socket-name`, and
   names combined counters `_if_rx_packets` and similar.
6. Exclusive CPUs are read from the container cgroup cpuset (static CPU
   manager), not from the Kubernetes Power Manager CRD as the existing launcher
   does. The `power.amdepyc.com/performance` request is kept unchanged.
7. Kubernetes ≥ 1.25 (no native sidecars are needed: the control API runs
   inside the main container, and the exporter sidecar has its own preStop).
8. Per-pod HPA targets (`8M` PPS, `800` sessions) are placeholders until they
   are calibrated with TRex.

## Open questions

1. **VF driver.** The design reference asks for `deviceType: vfio-pci`, but the
   repo's ConnectX VFs need the mlx5 bifurcated driver (`netdevice` + `isRdma`).
   Both policies are provided. Which NICs will production use?
2. **Who steers new sessions?** Which SMF (and NRF) will select among UPF
   replicas, and does it support load-aware selection and graceful UPF
   release? Alternatively, is a TEID-aware LB or SmartNIC in scope?
3. **Per-replica addressing.** How are N3/N4/N6 addresses, node-ids and UE IP
   pools allocated per replica: static pools, IPAM, or BGP-advertised /32s?
   Which BGP speaker (FRR sidecar, MetalLB/FRR-k8s, Cilium BGP)?
4. **Drain budget.** PDU sessions can live for hours. Should the UPF wait up to
   `UPF_DRAIN_TIMEOUT` (600s placeholder) and then drop the rest, or should
   the SMF release or relocate the remaining sessions?
5. **SR-IOV operator vs. device plugin.** Will the operator replace the current
   hand-managed device plugin (it reboots or drains nodes when it applies
   `numVfs`)?
6. **Calibration.** What per-pod zero-loss PPS and session capacity does the
   16-core pod achieve, and what headroom should the HPA keep?
7. **Pod deletion cost.** Should the production control API keep
   `pod-deletion-cost` updated (needs RBAC to patch its own pod), as the PoC does?
8. **Power management.** With `pmd-mgmt monitor` on, is `/sys/vector_rate_per_worker`
   or the empty-poll ratio preferred as a busyness signal over PPS?
