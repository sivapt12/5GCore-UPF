#!/usr/bin/env bash
# Offline validation of the kind PoC manifests and the production reference
# manifests (core-upg-vpp/manifests/hpa-sriov).
#   - kubeconform -strict against Kubernetes 1.33 schemas + CRD schemas
#     (SR-IOV operator CRDs are converted from the upstream CRD YAML)
#   - helm template with the Prometheus / Prometheus Adapter values files
#   - kubectl apply --dry-run=client when a cluster context is reachable
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
EXTRA_FILES=${EXTRA_FILES:-}
REPO=$(cd "$ROOT/../.." && pwd)
PROD="$REPO/core-upg-vpp/manifests/hpa-sriov"
K8S_VERSION=${K8S_VERSION:-1.33.1}
SRIOV_REF=${SRIOV_REF:-master}
SCHEMAS=$(mktemp -d)
trap 'rm -rf "$SCHEMAS"' EXIT

mkdir -p "$SCHEMAS/sriovnetwork.openshift.io"
for crd in sriovnetworknodepolicies sriovnetworks; do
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

mapfile -t PROD_FILES < <(find "$PROD" -name '*.yaml' ! -path '*/metrics/prometheus-*' ! -path '*/node-tuning/*' | sort)
mapfile -t POC_FILES < <(find "$ROOT/k8s" -name '*.yaml' | sort)

echo "== kubeconform (Kubernetes $K8S_VERSION, strict)"
kubeconform -strict -summary -kubernetes-version "$K8S_VERSION" \
  -schema-location default \
  -schema-location "$SCHEMAS/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
  -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
  "${POC_FILES[@]}" "${PROD_FILES[@]}" $EXTRA_FILES

echo "== KubeletConfiguration excerpt parses"
python3 -c 'import sys, yaml; d = yaml.safe_load(open(sys.argv[1])); assert d["kind"] == "KubeletConfiguration" and d["cpuManagerPolicy"] == "static"; print("ok", sys.argv[1])' \
  "$PROD/node-tuning/kubelet-config.yaml"

echo "== helm template with values files"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update prometheus-community >/dev/null
for pair in \
  "prometheus:$ROOT/monitoring/prometheus-values.yaml" \
  "prometheus-adapter:$ROOT/monitoring/prometheus-adapter-values.yaml" \
  "prometheus:$PROD/metrics/prometheus-scrape-config.yaml" \
  "prometheus-adapter:$PROD/metrics/prometheus-adapter-rules.yaml"; do
  chart=${pair%%:*}; values=${pair#*:}
  helm template t "prometheus-community/$chart" -f "$values" > "$SCHEMAS/rendered.yaml"
  kubeconform -strict -summary -kubernetes-version "$K8S_VERSION" -ignore-missing-schemas "$SCHEMAS/rendered.yaml" | sed "s|^|  [$chart $(basename "$values")] |"
done

echo "== shell / python syntax"
for f in "$ROOT"/demo.sh "$ROOT"/validate.sh "$ROOT"/images/testpmd/run-testpmd.sh "$REPO"/core-upg-vpp/scripts/k8s-lifecycle/*.sh "$REPO"/core-upg-vpp/scripts/k8s-lifecycle/drain.d/*.sh; do
  bash -n "$f"
done
python3 -c "import ast, sys; ast.parse(open(sys.argv[1]).read())" "$REPO/core-upg-vpp/scripts/k8s-lifecycle/upf_ctl_api.py"
echo "  ok"

if kubectl cluster-info >/dev/null 2>&1; then
  echo "== kubectl apply --dry-run=client (built-in kinds)"
  for f in "${POC_FILES[@]}" "$PROD/upf-hpa-deployment.yaml" "$PROD/upf-hpa.yaml" "$PROD/metrics/sriov-metrics-exporter.yaml"; do
    kubectl apply --dry-run=client -f "$f" -o name | sed 's/^/  /'
  done
fi
echo "ALL VALIDATION PASSED"
