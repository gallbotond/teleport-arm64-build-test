# syntax=docker/dockerfile:1

ARG TELEPORT_VERSION=v18.11.10
ARG TELEPORT_REPO=https://github.com/gravitational/teleport.git

# The pinned Teleport buildboxes used by this pipeline are ARM64 images.
ARG BUILDBOX_PLATFORM=linux/arm64

ARG BUILDBOX_NODE=ghcr.io/gravitational/teleport-buildbox-node@sha256:ccc4297f4a591c7e166f5dcfa294be1a24dbc8918fe6780abd550e33941c5e19
ARG BUILDBOX_CENTOS7=ghcr.io/gravitational/teleport-buildbox-centos7@sha256:b1a91bfb261b55a069fc3bf659a55a60c84405c0a9d12ad9b3eb852f4ff2ffc4

# Runtime bases are pinned as well so an upstream tag change cannot silently
# modify the resulting server image.
ARG RUNTIME_DEBIAN=docker.io/library/debian:12@sha256:f37a335e82bca302e955fa39f9dfe28f1be618f016f8a2b56318e5a5111afc26
ARG RUNTIME_DISTROLESS=gcr.io/distroless/cc-debian12@sha256:e5d81ddde149641e2a9ba55be4545bc125c67de07508b03ba4c22e6eb0ded5aa


# ---------------------------------------------------------------------------
# Build the Teleport OSS Web UI using Teleport's pinned Node buildbox.
#
# The generated assets are copied into the server source tree before the
# Teleport binary is built, allowing the upstream Makefile to embed them.
# ---------------------------------------------------------------------------
FROM --platform=${BUILDBOX_PLATFORM} ${BUILDBOX_NODE} AS webassets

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

RUN make ensure-webassets && \
    test -s webassets/teleport/index.html && \
    test -s webassets/oss-sha


# ---------------------------------------------------------------------------
# Build the Teleport server binary plus tctl and tsh.
#
# The previous pipeline used "make clean-build full". That target deliberately
# removes compiler caches and then builds every standalone client as well.
#
# Upstream's distroless image ships tctl and tsh next to teleport, and the
# admin procedures run "tctl" inside the auth pod. The three targets
# share one Go build cache in this RUN, so the clients add little build time.
# FIDO2=yes links libfido2 statically, as upstream's release builds do; the
# buildbox has libfido2 installed, so the Makefile default is a dynamic link
# that fails in the runtime image ("libfido2.so.1: cannot open shared object").
# tbot, fdpass-teleport and teleport-update are still left out.
# ---------------------------------------------------------------------------
FROM --platform=${BUILDBOX_PLATFORM} ${BUILDBOX_CENTOS7} AS binaries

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

COPY --from=webassets \
  --chown=ci:ci \
  /home/ci/teleport/webassets/teleport/ \
  webassets/teleport/

COPY --from=webassets \
  --chown=ci:ci \
  /home/ci/teleport/webassets/oss-sha \
  webassets/oss-sha

# Build parallelism. The default of 1 suits small workers.
ARG BUILD_JOBS=1
ENV GOMAXPROCS=${BUILD_JOBS} \
    GOFLAGS=-p=${BUILD_JOBS} \
    CARGO_BUILD_JOBS=${BUILD_JOBS}

# Build with the Go toolchain upstream pins for this release
# (build.assets/versions.mk), not whatever Go the buildbox ships, as
# ci/clients.Dockerfile does. The Makefile's RUNTIME only labels macOS
# packages and does not select the Go toolchain.
RUN go_version="$(sed -n 's/^GOLANG_VERSION ?= //p' build.assets/versions.mk)" && \
    test -n "$go_version" && \
    export GOTOOLCHAIN="$go_version" && \
    go version | grep -F "$go_version " && \
    /usr/bin/scl enable devtoolset-12 ' \
      VERSION="${TELEPORT_VERSION#v}" make -f version.mk setver && \
      make build/teleport build/tctl build/tsh -e \
        OS=linux \
        ARCH=arm64 \
        ADDFLAGS="" \
        PIV=yes \
        FIDO2=yes \
        REPRODUCIBLE=no \
    ' | tee /tmp/teleport-build.log && \
    for binary in teleport tctl tsh; do \
      test -s "build/${binary}" && \
      file "build/${binary}" | grep -Eq 'ARM aarch64|ARM64|aarch64' || exit 1; \
    done && \
    test -s webassets/teleport/index.html && \
    test -s webassets/oss-sha


# ---------------------------------------------------------------------------
# Collect runtime Debian packages required by Teleport's distroless layout.
#
# apt and the package tooling remain in this intermediate stage and are never
# copied into the final runtime image.
# ---------------------------------------------------------------------------
FROM ${RUNTIME_DEBIAN} AS runtime-deps

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN apt-get update

COPY --from=binaries \
  /home/ci/teleport/build.assets/charts/fetch-debs \
  ./

RUN ./fetch-debs \
      dumb-init \
      libpam0g \
      libaudit1 \
      libcap-ng0


# ---------------------------------------------------------------------------
# Assemble the minimal server filesystem.
#
# teleport, tctl and tsh are copied into /usr/local/bin, as upstream does.
# tbot and the helper binaries are not part of this image.
# ---------------------------------------------------------------------------
FROM ${RUNTIME_DEBIAN} AS runtime-rootfs

ARG TELEPORT_VERSION

RUN mkdir -p \
      /opt/staging/usr/local/bin \
      /opt/staging/etc/teleport \
      /opt/staging/var/lib/teleport \
      /opt/staging/var/lib/dpkg/status.d

COPY --from=binaries \
  /home/ci/teleport/build/teleport \
  /home/ci/teleport/build/tctl \
  /home/ci/teleport/build/tsh \
  /opt/staging/usr/local/bin/

RUN printf \
      'Package: teleport\nVersion: %s\nArchitecture: arm64\nDescription: Teleport\n' \
      "${TELEPORT_VERSION#v}" \
      > /opt/staging/var/lib/dpkg/status.d/teleport && \
    chmod 0755 /opt/staging/usr/local/bin/teleport \
               /opt/staging/usr/local/bin/tctl \
               /opt/staging/usr/local/bin/tsh && \
    chmod 0755 /opt/staging/etc/teleport && \
    chmod 0700 /opt/staging/var/lib/teleport && \
    chown 65532:65532 /opt/staging/var/lib/teleport

RUN /opt/staging/usr/local/bin/teleport version \
      | grep -F "Teleport ${TELEPORT_VERSION}" && \
    /opt/staging/usr/local/bin/tctl version \
      | grep -F "Teleport ${TELEPORT_VERSION}" && \
    /opt/staging/usr/local/bin/tsh version --client \
      | grep -F "Teleport ${TELEPORT_VERSION}"


# ---------------------------------------------------------------------------
# Final hardened Teleport server runtime.
#
# - pinned minimal distroless base
# - no shell or package manager
# - no compiler/build toolchain
# - teleport, tctl and tsh only
# - non-root by default
# ---------------------------------------------------------------------------
FROM ${RUNTIME_DISTROLESS} AS runtime-image

ARG TELEPORT_VERSION

COPY --from=runtime-rootfs \
  /opt/staging \
  /

COPY --from=runtime-deps \
  /opt/staging/root \
  /

COPY --from=runtime-deps \
  /opt/staging/status \
  /var/lib/dpkg/status.d

ENV TELEPORT_TOOLS_VERSION=off

LABEL org.opencontainers.image.version="${TELEPORT_VERSION}" \
      org.opencontainers.image.source="https://github.com/gravitational/teleport"

USER 65532:65532

STOPSIGNAL SIGQUIT

ENTRYPOINT ["/usr/bin/dumb-init", "/usr/local/bin/teleport", "start", "-c", "/etc/teleport/teleport.yaml"]


# ---------------------------------------------------------------------------
# Smoke-test the exact final runtime filesystem.
# ---------------------------------------------------------------------------
FROM ${RUNTIME_DEBIAN} AS runtime-image-smoke

ARG TELEPORT_VERSION

COPY --from=runtime-image / /runtime-rootfs/

# Server binary and the admin clients must exist.
RUN test -x /runtime-rootfs/usr/local/bin/teleport && \
    test -x /runtime-rootfs/usr/local/bin/tctl && \
    test -x /runtime-rootfs/usr/local/bin/tsh

# tbot and the helper binaries must not exist in the server image.
RUN test ! -e /runtime-rootfs/usr/local/bin/tbot && \
    test ! -e /runtime-rootfs/usr/local/bin/fdpass-teleport && \
    test ! -e /runtime-rootfs/usr/local/bin/teleport-update

# The default writable data directory must belong to the non-root runtime UID.
RUN test "$(stat -c '%u:%g' /runtime-rootfs/var/lib/teleport)" = \
    "65532:65532" && \
    test "$(stat -c '%a' /runtime-rootfs/var/lib/teleport)" = "700"

# Exercise the real init + Teleport binary as the configured non-root user.
RUN chroot \
      --userspec=65532:65532 \
      /runtime-rootfs \
      /usr/bin/dumb-init \
      /usr/local/bin/teleport \
      version \
      | grep -F "Teleport ${TELEPORT_VERSION}"
# tctl must run as the same non-root user: it is executed in the auth pod.
# It reads ~/.tsh, so HOME must be the one a pod gets for 65532 from the
# distroless /etc/passwd; chroot alone would keep the build's /root.
RUN grep -q '^nonroot:x:65532:65532:.*:/home/nonroot:' /runtime-rootfs/etc/passwd && \
    test "$(stat -c '%u' /runtime-rootfs/home/nonroot)" = "65532" && \
    HOME=/home/nonroot chroot \
      --userspec=65532:65532 \
      /runtime-rootfs \
      /usr/local/bin/tctl \
      version \
      | grep -F "Teleport ${TELEPORT_VERSION}"
