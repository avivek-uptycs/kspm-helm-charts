# CI tool image for kspm-helm-charts regression automation.
# Every tool version is pinned here. To upgrade a tool, change its ARG and rebuild.

FROM alpine:3.20

ARG HELM_VERSION=v3.22.1
ARG HELM_UNITTEST_VERSION=v1.2.1
ARG KUBECONFORM_VERSION=v0.8.0
ARG DYFF_VERSION=v1.12.0
ARG YQ_VERSION=v4.54.3
# Set automatically by docker buildx (amd64 / arm64); defaults to amd64.
ARG TARGETARCH=amd64

# Basic helpers: git, jq, bash, curl, make
RUN apk add --no-cache bash ca-certificates curl git jq make

# helm
RUN curl -fsSL "https://get.helm.sh/helm-${HELM_VERSION}-linux-${TARGETARCH}.tar.gz" \
      | tar -xz -C /tmp \
 && mv /tmp/linux-${TARGETARCH}/helm /usr/local/bin/helm \
 && rm -rf /tmp/linux-${TARGETARCH}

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
