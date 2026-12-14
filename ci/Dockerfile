# Minimal trusted CI verification image for Step 2 (preview deploy, sealed holdout
# execution, and POST /verify orchestration). Never executes untrusted PR code
# (no JDK, no Maven, no coding agent).
FROM registry.access.redhat.com/ubi9/ubi-minimal:latest

ARG TARGETARCH=amd64
ARG KUBECTL_VERSION=v1.35.3
ARG GH_VERSION=2.83.2

RUN microdnf install -y curl-minimal git jq tar gzip shadow-utils \
    && microdnf clean all \
    && useradd -m -u 1001 ci

RUN curl -fsSL "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl" \
        -o /usr/local/bin/kubectl \
    && chmod 0755 /usr/local/bin/kubectl \
    && curl -fsSL "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_${TARGETARCH}.tar.gz" \
        | tar -xz --strip-components=2 -C /usr/local/bin "gh_${GH_VERSION}_linux_${TARGETARCH}/bin/gh" \
    && chmod 0755 /usr/local/bin/gh

USER 1001
WORKDIR /workspace
