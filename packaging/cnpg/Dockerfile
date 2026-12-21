# Copyright (c) 2026 dataStone Inc.
# SPDX-License-Identifier: MIT
#
# CloudNativePG image-volume extension image for pg_repack_safe.
#
# The image holds only the extension's files, in the layout CloudNativePG
# mounts at /extensions/pg_repack_safe (doc/kubernetes.md):
#   /lib/pg_repack_safe.so
#   /share/extension/pg_repack_safe.control, pg_repack_safe--*.sql
#   /licenses/pg_repack_safe/LICENSE
#
# The library is built against PostgreSQL from apt.postgresql.org, the
# packages the ghcr.io/cloudnative-pg/postgresql images are made from, on the
# Debian release those images use. Build from the repository root:
#
#   docker build -f packaging/cnpg/Dockerfile \
#       --build-arg DISTRO=trixie -t pg_repack_safe:dev .

ARG DISTRO=trixie

FROM debian:${DISTRO}-slim AS builder
ARG PG_MAJOR=19

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates postgresql-common gcc make \
    && /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y \
    && apt-get install -y --no-install-recommends \
        postgresql-server-dev-${PG_MAJOR} \
    && rm -rf /var/lib/apt/lists/*

# Only the files the build reads: an object file left in a developer's
# checkout must not be linked in place of a fresh compile.
WORKDIR /build
COPY Makefile LICENSE pg_repack_safe.control pg_repack_safe--*.sql ./
COPY src/pg_repack_safe.c src/

RUN make PG_CONFIG=/usr/lib/postgresql/${PG_MAJOR}/bin/pg_config WERROR=1 \
    && mkdir -p /out/lib /out/share/extension /out/licenses/pg_repack_safe \
    && cp pg_repack_safe.so /out/lib/ \
    && cp pg_repack_safe.control pg_repack_safe--*.sql /out/share/extension/ \
    && cp LICENSE /out/licenses/pg_repack_safe/

FROM scratch
ARG PG_MAJOR=19
ARG DISTRO=trixie
ARG VERSION=dev
LABEL org.opencontainers.image.title="pg_repack_safe" \
      org.opencontainers.image.description="pg_repack_safe for CloudNativePG image volumes (PostgreSQL ${PG_MAJOR}, Debian ${DISTRO})" \
      org.opencontainers.image.source="https://github.com/datastone-inc/pg_repack_safe" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.base.name="debian:${DISTRO}-slim" \
      io.cloudnativepg.image.base.pgmajor="${PG_MAJOR}" \
      io.cloudnativepg.image.base.os="${DISTRO}"
COPY --from=builder /out/ /
