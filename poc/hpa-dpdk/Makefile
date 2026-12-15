CLUSTER ?= hpa-dpdk
SCALE_DOWN_WINDOW ?= 300
export CLUSTER SCALE_DOWN_WINDOW

.PHONY: demo preflight render setup part1 part2 build test validate teardown clean

## Full run: cluster + monitoring + cgroup-CPU-HPA anti-pattern + max/all C0 utilisation HPA.
demo:
	./demo.sh all

## Existing cluster: KUBE_CONTEXT=<ctx> REGISTRY=<host/path> make demo   (see README.md)
preflight:
	./demo.sh preflight

render:
	./demo.sh render

setup:
	./demo.sh setup

part1:
	./demo.sh part1

part2:
	./demo.sh part2

build:
	cd app && go vet ./... && CGO_ENABLED=0 go build -o ../bin/ ./cmd/...

## Offline schema + promtool rule validation of the PoC and the production reference manifests.
validate:
	./validate.sh

## Existing cluster: removes the hpa-poc namespace and the VF pool patch
## (TEARDOWN_MONITORING=1 also removes Prometheus + Adapter).
teardown:
	./demo.sh teardown

clean:
	kind delete cluster --name $(CLUSTER)
