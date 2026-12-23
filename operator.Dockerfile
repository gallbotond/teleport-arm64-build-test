# syntax=docker/dockerfile:1

# Teleport Kubernetes operator.
#
# Upstream publishes this image under the Teleport Community Edition licence,
# the same as the server image, so it is built here from the unmodified
# AGPLv3 source at the release pinned in VERSION. The build follows upstream's
# integrations/operator/Dockerfile: one CGO go build with the
# kustomize_disable_go_plugin_support tag, on distroless cc-debian12.

ARG TELEPORT_VERSION=v19.0.2
ARG TELEPORT_REPO=https://github.com/gravitational/teleport.git

# Same pinned buildbox and runtime bases as Dockerfile.
ARG BUILDBOX_PLATFORM=linux/arm64
ARG BUILDBOX_CENTOS7=ghcr.io/gravitational/teleport-buildbox-centos7@sha256:d7dc41ff2187bf467b6732ab5ada3a70904c55df961a344f1039efc7e303e147
ARG RUNTIME_DEBIAN=docker.io/library/debian:12@sha256:f37a335e82bca302e955fa39f9dfe28f1be618f016f8a2b56318e5a5111afc26
ARG RUNTIME_DISTROLESS=gcr.io/distroless/cc-debian12@sha256:e5d81ddde149641e2a9ba55be4545bc125c67de07508b03ba4c22e6eb0ded5aa


# ---------------------------------------------------------------------------
# Build the operator binary.
#
# The buildbox ships the Go toolchain go.mod asks for and devtoolset-12 for
# CGO, which github.com/gravitational/teleport/lib/system needs.
# ---------------------------------------------------------------------------
FROM --platform=${BUILDBOX_PLATFORM} ${BUILDBOX_CENTOS7} AS operator-binary

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ARG TELEPORT_VERSION
ARG TELEPORT_REPO

USER ci
WORKDIR /home/ci

RUN uname -m | grep -Eq '^(aarch64|arm64)$'

RUN git clone \
      --depth 1 \
      --single-branch \
      --branch "${TELEPORT_VERSION}" \
      "${TELEPORT_REPO}" \
      teleport

WORKDIR /home/ci/teleport

RUN test "$(git rev-parse HEAD)" = \
         "$(git rev-parse "${TELEPORT_VERSION}^{commit}")" && \
    echo "Teleport source verified: ${TELEPORT_VERSION} $(git rev-parse HEAD)"

# The version the operator reports comes from api/version.go in the source.
RUN grep -Fq "const Version = \"${TELEPORT_VERSION#v}\"" api/version.go

# Build parallelism. The default of 1 suits small workers.
ARG BUILD_JOBS=1
ENV GOMAXPROCS=${BUILD_JOBS} \
    GOFLAGS=-p=${BUILD_JOBS}

# Build with the Go toolchain upstream pins for this release
# (build.assets/versions.mk), instead of
# trusting that the buildbox Go matches go.mod.
RUN go_version="$(sed -n 's/^GOLANG_VERSION ?= //p' build.assets/versions.mk)" && \
    test -n "$go_version" && \
    export GOTOOLCHAIN="$go_version" && \
    go version | grep -F "$go_version " && \
    /usr/bin/scl enable devtoolset-12 ' \
      CGO_ENABLED=1 GOOS=linux GOARCH=arm64 \
      go build \
        -tags kustomize_disable_go_plugin_support \
        -o build/teleport-operator \
        github.com/gravitational/teleport/integrations/operator \
    ' && \
    file build/teleport-operator | grep -Eq 'ARM aarch64|ARM64|aarch64' && \
    go version -m build/teleport-operator \
      | grep -Eq '^[[:space:]]+path[[:space:]]+github.com/gravitational/teleport/integrations/operator$'


# ---------------------------------------------------------------------------
# Final operator runtime.
#
# Same layout as upstream: the binary at /teleport-operator. The chart runs
# it as 65532 with a read-only root filesystem and sets the command itself.
# ---------------------------------------------------------------------------
FROM ${RUNTIME_DISTROLESS} AS operator-image

ARG TELEPORT_VERSION

COPY --from=operator-binary \
  --chmod=0755 \
  /home/ci/teleport/build/teleport-operator \
  /teleport-operator

LABEL org.opencontainers.image.version="${TELEPORT_VERSION}" \
      org.opencontainers.image.source="https://github.com/gravitational/teleport"

USER 65532:65532

ENTRYPOINT ["/teleport-operator"]


# ---------------------------------------------------------------------------
# Smoke-test the exact final operator filesystem.
# ---------------------------------------------------------------------------
FROM ${RUNTIME_DEBIAN} AS operator-image-smoke

COPY --from=operator-image / /runtime-rootfs/

RUN test -x /runtime-rootfs/teleport-operator

# Only the operator: no server, client or build binaries.
RUN for binary in teleport tctl tsh tbot go gcc; do \
      test ! -e "/runtime-rootfs/usr/local/bin/${binary}" && \
      test ! -e "/runtime-rootfs/usr/bin/${binary}" || exit 1; \
    done

# Run the binary as the non-root user. -h prints the flags and exits 0
# without contacting a cluster; the chart passes these flags.
RUN chroot \
      --userspec=65532:65532 \
      /runtime-rootfs \
      /teleport-operator -h 2> /tmp/operator-help.txt && \
    grep -Fq -- '-auth-server' /tmp/operator-help.txt && \
    grep -Fq -- '-namespace' /tmp/operator-help.txt
