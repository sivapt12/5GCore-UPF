# HPA for DPDK poll-mode apps: PoC (kind or any Kubernetes cluster)

Runnable without SR-IOV hardware, on a throw-away kind cluster or on an existing cluster. The design, the production manifests and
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

## Run on an existing Kubernetes cluster

Set `KUBE_CONTEXT` and the same script deploys to that cluster instead of creating kind.

Needs: a kubeconfig context allowed to create namespaces, cluster roles, APIServices and
to patch node status; Kubernetes 1.24+; helm 3, jq, kubectl; a container CLI and a
registry the nodes can pull from; and one schedulable node with about 6 free CPUs
(part 2 runs up to 4 pods that each pin 1 CPU).

```bash
cd poc/hpa-dpdk
export KUBE_CONTEXT=<context>
export REGISTRY=registry.example.com/hpa-poc   # images are built and pushed here
export PLATFORM=linux/amd64                    # only if the build host differs from the nodes
./demo.sh preflight                            # read-only: tools, versions, capacity, metrics APIs, images
./demo.sh all                                  # setup + part 1 + part 2 (about 20 min)
./demo.sh teardown                             # TEARDOWN_MONITORING=1 TEARDOWN_METRICS_SERVER=1 also remove the add-ons
```

What it changes in the cluster:

| Object | Detail |
|---|---|
| Namespace `hpa-poc` | PoC workloads and HPAs. `teardown` deletes it |
| Namespace `$MON_NS` (`monitoring`) | Helm releases `prometheus` and `prometheus-adapter` with the scaling rules |
| `metrics.k8s.io` | metrics-server is installed only if the API is missing; an existing one is reused |
| `custom.metrics.k8s.io`, `external.metrics.k8s.io` | Served by the Adapter. If another provider (KEDA, another adapter) already owns them, `preflight` and `setup` refuse unless `ALLOW_METRICS_API_TAKEOVER=1` |
| One node's status | Extended resource `poc.dpdk.io/vf` = 4 emulates the pre-provisioned VF pool. `teardown` removes it |

| Variable | Default | Meaning |
|---|---|---|
| `KUBE_CONTEXT` | unset | Selects existing-cluster mode. Unset means a kind cluster `$CLUSTER` |
| `REGISTRY`, `IMAGE_TAG` | unset, `dev` | Push target for `hpa-dpdk-app` and `testpmd`; pull policy becomes `Always` |
| `SKIP_IMAGE_BUILD=1` | 0 | Use `IMG_APP` / `IMG_TESTPMD` as they are (already in a registry or on the nodes) |
| `PLATFORM`, `CONTAINER_CLI` | unset, `docker` | Build platform and `docker` or `podman` |
| `VF_NODE`, `VF_POOL`, `VF_RESOURCE` | first worker, 4, `poc.dpdk.io/vf` | Where and how large the emulated VF pool is, and its resource name |
| `ADVERTISE_VF=0` | 1 | Do not patch a node; use `VF_RESOURCE` as a real device plugin advertises it |
| `MON_NS` | `monitoring` | Namespace for Prometheus and the Adapter |
| `METRICS_SERVER_MANIFEST` | upstream URL | URL or file, for clusters without internet access |

`./demo.sh render` prints the manifests as they would be applied, without touching a cluster.

Notes:

* No registry? Preload the images on the node instead, for example
  `docker save poc/hpa-dpdk-app:dev | ctr -n k8s.io images import -`, and use `SKIP_IMAGE_BUILD=1`.
* The namespace has no Pod Security labels. The pods need no privileges or capabilities
  (app: non-root; testpmd: root without capabilities), so the baseline profile admits them.
* On nodes with the static CPU manager the `pmd-app` pods are Guaranteed with an integer CPU
  request, so they get exclusive cores, which matches the production setup.
* The charts and images come from `prometheus-community`, `quay.io` and `registry.k8s.io`;
  mirror them for air-gapped clusters.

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
