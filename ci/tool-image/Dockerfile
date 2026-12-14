# CI tool image for kspm-helm-charts regression automation.
# Every tool version is pinned here. To upgrade a tool, change its ARG and rebuild.

FROM alpine:3.20

ARG HELM_VERSION=v3.22.1
ARG HELM_UNITTEST_VERSION=v1.2.1
ARG KUBECONFORM_VERSION=v0.8.0
ARG DYFF_VERSION=v1.12.0
ARG YQ_VERSION=v4.54.3
# E1 (cluster tests): kubectl pinned to the QA cluster's minor version (server v1.30.5; kubectl supports +-1 minor),
# helm 4 = the Helm the QA cluster uses (v4.3.2), installed as "helm4" next to helm 3 ("helm", unit tests).
ARG KUBECTL_VERSION=v1.30.14
ARG HELM4_VERSION=v4.3.2
# Set automatically by docker buildx (amd64 / arm64); defaults to amd64.
ARG TARGETARCH=amd64

# Basic helpers: git, jq, bash, curl, make; util-linux for flock (cluster-lock tests)
RUN apk add --no-cache bash ca-certificates curl git jq make util-linux

# helm
RUN curl -fsSL "https://get.helm.sh/helm-${HELM_VERSION}-linux-${TARGETARCH}.tar.gz" \
      | tar -xz -C /tmp \
 && mv /tmp/linux-${TARGETARCH}/helm /usr/local/bin/helm \
 && rm -rf /tmp/linux-${TARGETARCH}

# helm 4 as "helm4" (sha256 checked). Wrapper: own plugin folder, so helm 4 never loads the helm 3 plugins
# (helm-unittest) and helm 3 never sees anything of helm 4.
RUN curl -fsSL -o /tmp/helm4.tgz "https://get.helm.sh/helm-${HELM4_VERSION}-linux-${TARGETARCH}.tar.gz" \
 && echo "$(curl -fsSL "https://get.helm.sh/helm-${HELM4_VERSION}-linux-${TARGETARCH}.tar.gz.sha256sum" | awk '{print $1}')  /tmp/helm4.tgz" | sha256sum -c - \
 && tar -xzf /tmp/helm4.tgz -C /tmp \
 && mkdir -p /opt/helm4/bin && mv /tmp/linux-${TARGETARCH}/helm /opt/helm4/bin/helm \
 && rm -rf /tmp/helm4.tgz /tmp/linux-${TARGETARCH} \
 && mkdir -p /opt/helm4/plugins \
 && printf '#!/bin/sh\nHELM_PLUGINS=/opt/helm4/plugins exec /opt/helm4/bin/helm "$@"\n' > /usr/local/bin/helm4 \
 && chmod +x /usr/local/bin/helm4 /opt/helm4/bin/helm

# kubectl (sha256 checked)
RUN curl -fsSL -o /usr/local/bin/kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl" \
 && echo "$(curl -fsSL "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl.sha256")  /usr/local/bin/kubectl" | sha256sum -c - \
 && chmod +x /usr/local/bin/kubectl

# kubeconform
RUN curl -fsSL "https://github.com/yannh/kubeconform/releases/download/${KUBECONFORM_VERSION}/kubeconform-linux-${TARGETARCH}.tar.gz" \
      | tar -xz -C /usr/local/bin kubeconform

# dyff
RUN curl -fsSL "https://github.com/homeport/dyff/releases/download/${DYFF_VERSION}/dyff_${DYFF_VERSION#v}_linux_${TARGETARCH}.tar.gz" \
      | tar -xz -C /usr/local/bin dyff

# yq
RUN curl -fsSL -o /usr/local/bin/yq \
      "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_${TARGETARCH}" \
 && chmod +x /usr/local/bin/yq

# helm-unittest plugin, installed to a fixed shared path so it works
# no matter which user Jenkins runs the container as.
ENV HELM_PLUGINS=/opt/helm/plugins \
    HELM_CACHE_HOME=/tmp/helm/cache \
    HELM_CONFIG_HOME=/tmp/helm/config \
    HELM_DATA_HOME=/tmp/helm/data
RUN mkdir -p "$HELM_PLUGINS" \
 && helm plugin install https://github.com/helm-unittest/helm-unittest --version "${HELM_UNITTEST_VERSION}" \
 && chmod -R a+rX "$HELM_PLUGINS" \
 && rm -rf /tmp/helm

COPY versions.sh /usr/local/bin/versions
RUN chmod +x /usr/local/bin/versions

WORKDIR /workspace
CMD ["versions"]
