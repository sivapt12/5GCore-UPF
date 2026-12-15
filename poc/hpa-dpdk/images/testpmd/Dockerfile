# Real DPDK dpdk-testpmd (Ubuntu 24.04, DPDK 23.11) on a virtual port with no
# RX traffic. Used only to show that a DPDK PMD pins its cores at ~100% CPU
# while forwarding 0 PPS, which makes CPU-based HPA meaningless.
FROM ubuntu:24.04
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends dpdk dpdk-dev \
 && rm -rf /var/lib/apt/lists/*
COPY run-testpmd.sh /usr/local/bin/run-testpmd.sh
ENTRYPOINT ["/usr/local/bin/run-testpmd.sh"]
