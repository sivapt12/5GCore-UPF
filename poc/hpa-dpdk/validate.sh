#!/usr/bin/env bash
# Offline validation of the kind PoC manifests and the production reference
# manifests (core-upg-vpp/manifests/hpa-sriov).
#   - kubeconform -strict against Kubernetes 1.33 schemas + CRD schemas
#     (SR-IOV operator CRDs are converted from the upstream CRD YAML)
#   - helm template with the Prometheus / Prometheus Adapter values files
#   - promtool check + unit tests of the scaling recording rules (PoC and
#     production: max-across-pods scale-out, all-vCPU C0 scale-in, hold band)
#   - kubectl apply --dry-run=client when a cluster context is reachable
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
EXTRA_FILES=${EXTRA_FILES:-}
REPO=$(cd "$ROOT/../.." && pwd)
PROD="$REPO/core-upg-vpp/manifests/hpa-sriov"
K8S_VERSION=${K8S_VERSION:-1.33.1}
SRIOV_REF=${SRIOV_REF:-master}
PROM_IMAGE=${PROM_IMAGE:-prom/prometheus:v3.5.0}
SCHEMAS=$(mktemp -d)
trap 'rm -rf "$SCHEMAS"' EXIT

mkdir -p "$SCHEMAS/sriovnetwork.openshift.io"
for crd in sriovnetworknodepolicies sriovnetworks sriovnetworkpoolconfigs; do
  curl -fsSL "https://raw.githubusercontent.com/k8snetworkplumbingwg/sriov-network-operator/${SRIOV_REF}/config/crd/bases/sriovnetwork.openshift.io_${crd}.yaml" \
    | python3 -c '
import json, sys, yaml
def strict(n):
    if isinstance(n, dict):
        if "properties" in n and "additionalProperties" not in n:
            n["additionalProperties"] = False
        for k, v in n.items():
            if k not in ("metadata",):
                strict(v)
    elif isinstance(n, list):
        for v in n:
            strict(v)
    return n
crd = yaml.safe_load(sys.stdin)
kind = crd["spec"]["names"]["kind"].lower()
for v in crd["spec"]["versions"]:
    s = strict(v["schema"]["openAPIV3Schema"])
    json.dump(s, open(f"'"$SCHEMAS"'/sriovnetwork.openshift.io/{kind}_{v["name"]}.json", "w"))
'
done

# Helm values files, the kubelet excerpt and promtool tests are not cluster objects.
mapfile -t PROD_FILES < <(find "$PROD" -name '*.yaml' ! -path '*/metrics/prometheus-*' ! -name 'upf-scaling-rules*.yaml' ! -path '*/node-tuning/*' | sort)
mapfile -t DEMO_FILES < <(find "$REPO/core-upg-vpp/scripts/hpa-demo/manifests" -name '*.yaml' | sort)
mapfile -t POC_FILES < <(find "$ROOT/k8s" -name '*.yaml' | sort)

echo "== kubeconform (Kubernetes $K8S_VERSION, strict)"
kubeconform -strict -summary -kubernetes-version "$K8S_VERSION" \
  -schema-location default \
  -schema-location "$SCHEMAS/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
  -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
  "${POC_FILES[@]}" "${PROD_FILES[@]}" "${DEMO_FILES[@]}" $EXTRA_FILES

echo "== KubeletConfiguration excerpt parses"
python3 -c 'import sys, yaml; d = yaml.safe_load(open(sys.argv[1])); assert d["kind"] == "KubeletConfiguration" and d["cpuManagerPolicy"] == "static"; print("ok", sys.argv[1])' \
  "$PROD/node-tuning/kubelet-config.yaml"

echo "== helm template with values files"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update prometheus-community >/dev/null
for pair in \
  "prometheus:$ROOT/monitoring/prometheus-values.yaml" \
  "prometheus-adapter:$ROOT/monitoring/prometheus-adapter-values.yaml" \
  "prometheus:$PROD/metrics/prometheus-scrape-config.yaml,$PROD/metrics/upf-scaling-rules.yaml" \
  "prometheus-adapter:$PROD/metrics/prometheus-adapter-rules.yaml"; do
  chart=${pair%%:*}; values=${pair#*:}
  helm template t "prometheus-community/$chart" $(printf -- '-f %s ' ${values//,/ }) > "$SCHEMAS/rendered.yaml"
  kubeconform -strict -summary -kubernetes-version "$K8S_VERSION" -ignore-missing-schemas "$SCHEMAS/rendered.yaml" | sed "s|^|  [$chart $(basename "$values")] |"
done

echo "== promtool: scaling recording rules ($PROM_IMAGE)"
for pair in "poc:$ROOT/monitoring/prometheus-values.yaml:$ROOT/tests/pmd-scaling-rules.test.yaml" \
            "prod:$PROD/metrics/upf-scaling-rules.yaml:$PROD/metrics/upf-scaling-rules.test.yaml"; do
  IFS=: read -r name values tests <<< "$pair"
  mkdir -p "$SCHEMAS/rules-$name"
  python3 -c 'import sys, yaml; yaml.safe_dump(yaml.safe_load(open(sys.argv[1]))["serverFiles"]["recording_rules.yml"], open(sys.argv[2], "w"))' \
    "$values" "$SCHEMAS/rules-$name/rules.yml"
  cp "$tests" "$SCHEMAS/rules-$name/test.yaml"
  chmod -R a+rX "$SCHEMAS"
  docker run --rm -v "$SCHEMAS/rules-$name:/w" -w /w --entrypoint promtool "$PROM_IMAGE" check rules rules.yml | sed "s|^|  [$name] |"
  docker run --rm -v "$SCHEMAS/rules-$name:/w" -w /w --entrypoint promtool "$PROM_IMAGE" test rules test.yaml | sed "s|^|  [$name] |"
done

echo "== demo.sh render: default and existing-cluster (registry + real VF resource) manifests"
"$ROOT/demo.sh" render > "$SCHEMAS/render-kind.yaml"
REGISTRY=registry.example.com:5000/hpa-poc IMAGE_TAG=v1 VF_RESOURCE=openshift.io/mlx_vf_n4_dpdk "$ROOT/demo.sh" render > "$SCHEMAS/render-existing.yaml"
if grep -qE 'poc/(hpa-dpdk-app|testpmd):dev|poc\.dpdk\.io/vf: ' "$SCHEMAS/render-existing.yaml"; then echo "  render left kind defaults in the existing-cluster manifests"; exit 1; fi
grep -q 'image: registry.example.com:5000/hpa-poc/hpa-dpdk-app:v1' "$SCHEMAS/render-existing.yaml"
grep -q 'openshift.io/mlx_vf_n4_dpdk: "1"' "$SCHEMAS/render-existing.yaml"
grep -q 'imagePullPolicy: Always' "$SCHEMAS/render-existing.yaml"
for r in kind existing; do
  kubeconform -strict -summary -kubernetes-version "$K8S_VERSION" "$SCHEMAS/render-$r.yaml" | sed "s|^|  [render $r] |"
done

echo "== shell / python syntax"
for f in "$ROOT"/demo.sh "$ROOT"/validate.sh "$ROOT"/images/testpmd/run-testpmd.sh \
         "$REPO"/core-upg-vpp/scripts/k8s-lifecycle/*.sh \
         "$REPO"/core-upg-vpp/scripts/k8s-lifecycle/drain.d/*.sh \
         "$REPO"/core-upg-vpp/scripts/hpa-demo/*.sh; do
  bash -n "$f"
done
for py in "$REPO"/core-upg-vpp/scripts/k8s-lifecycle/upf_ctl_api.py \
          "$REPO"/core-upg-vpp/scripts/hpa-demo/*.py; do
  python3 -c "import ast, sys; ast.parse(open(sys.argv[1]).read())" "$py"
done
python3 -c 'import ast, sys, yaml; [ast.parse(d["data"]["exporter.py"]) for d in yaml.safe_load_all(open(sys.argv[1])) if d["kind"] == "ConfigMap"]' \
  "$PROD/metrics/upf-cstate-exporter.yaml"
echo "  ok"

if kubectl cluster-info >/dev/null 2>&1; then
  echo "== kubectl apply --dry-run=client (built-in kinds)"
  for f in "${POC_FILES[@]}" "$PROD/upf-hpa-deployment.yaml" "$PROD/upf-hpa.yaml" "$PROD/alternatives/upf-hpa-resource-cpu.yaml" \
           "$PROD/metrics/sriov-metrics-exporter.yaml" "$PROD/metrics/upf-cstate-exporter.yaml"; do
    kubectl apply --dry-run=client -f "$f" -o name | sed 's/^/  /'
  done
fi
echo "ALL VALIDATION PASSED"
