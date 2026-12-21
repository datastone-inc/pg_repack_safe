# Copyright (c) 2026 dataStone Inc.
# SPDX-License-Identifier: MIT
#
# A Spilo image (Zalando Postgres Operator) with pg_repack_safe added.
#
# SPILO_IMAGE names a Spilo image with PostgreSQL 19 as its PGVERSION. Zalando
# publishes none yet, and Spilo's own build does not complete for 19
# (doc/kubernetes.md, Zalando Postgres Operator), so this file is untested.
# Build from the repository root:
#
#   docker build -f packaging/spilo/Dockerfile \
#       --build-arg SPILO_IMAGE=<your spilo-19 image> -t spilo-19-repack-safe .
#
# The library is built on Spilo's base, ubuntu:22.04, against PostgreSQL from
# apt.postgresql.org, where Spilo's PostgreSQL comes from.

ARG SPILO_IMAGE

FROM ubuntu:22.04 AS builder
ARG PG_MAJOR=19

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates gnupg postgresql-common gcc make \
    && /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y \
    && apt-get install -y --no-install-recommends \
        postgresql-server-dev-${PG_MAJOR} \
    && rm -rf /var/lib/apt/lists/*

# Only the files the build reads: an object file left in a developer's
# checkout must not be linked in place of a fresh compile.
WORKDIR /build
COPY Makefile LICENSE pg_repack_safe.control pg_repack_safe--*.sql ./
COPY src/pg_repack_safe.c src/

RUN make PG_CONFIG=/usr/lib/postgresql/${PG_MAJOR}/bin/pg_config WERROR=1

FROM ${SPILO_IMAGE}
ARG PG_MAJOR=19
COPY --from=builder /build/pg_repack_safe.so /usr/lib/postgresql/${PG_MAJOR}/lib/
COPY --from=builder /build/pg_repack_safe.control /build/pg_repack_safe--*.sql \
    /usr/share/postgresql/${PG_MAJOR}/extension/
COPY --from=builder /build/LICENSE /licenses/pg_repack_safe/LICENSE
