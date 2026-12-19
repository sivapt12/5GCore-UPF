FROM ubuntu:22.04

ENV DEBIAN_FRONTEND=noninteractive
ENV UPF_HOME=/5gupf

RUN apt-get -qq update \
 && apt-get -qq install --no-install-recommends \
      python3 \
      iproute2 \
      ethtool \
      curl \
      jq \
      ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && groupadd -f vpp \
 && mkdir -p /run/vpp $UPF_HOME/scripts

COPY core-upg-vpp/scripts/k8s-lifecycle $UPF_HOME/scripts/k8s-lifecycle
COPY core-upg-vpp/scripts/hpa-demo/vpp_runtime.py /usr/local/bin/vpp
COPY core-upg-vpp/scripts/hpa-demo/vppctl_cli.py /usr/local/bin/vppctl
COPY core-upg-vpp/scripts/hpa-demo/vpp_prometheus_export.py /usr/local/bin/vpp_prometheus_export
COPY core-upg-vpp/scripts/hpa-demo/upf_k8s_demo_init.sh /usr/local/bin/upf_k8s_demo_init.sh
COPY core-upg-vpp/scripts/hpa-demo/smf_gnb_sim.py /usr/local/bin/smf_gnb_sim.py

RUN chmod +x \
      $UPF_HOME/scripts/k8s-lifecycle/*.sh \
      $UPF_HOME/scripts/k8s-lifecycle/upf_ctl_api.py \
      $UPF_HOME/scripts/k8s-lifecycle/drain.d/*.sh \
      /usr/local/bin/vpp \
      /usr/local/bin/vppctl \
      /usr/local/bin/vpp_prometheus_export \
      /usr/local/bin/upf_k8s_demo_init.sh \
      /usr/local/bin/smf_gnb_sim.py
