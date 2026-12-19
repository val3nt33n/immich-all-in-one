# syntax=docker/dockerfile:1

ARG IMMICH_VERSION=release
ARG IMMICH_ML_VERSION=${IMMICH_VERSION}
ARG VALKEY_VERSION=9
ARG PG_MAJOR=19
ARG VECTORCHORD_VERSION=1.5.0
ARG UPGRADABLE_MAJORS="14 15 16 17 18"

# Architecture-specific Machine Learning variants:
# - amd64 (e.g., Intel Twin Lake N150): OpenVINO iGPU acceleration with automatic CPU fallback
# - arm64 (e.g., Radxa Dragon Q6A / Qualcomm QCS6490): ARM64 CPU (ONNX Runtime NEON/SIMD)
ARG ML_VARIANT_AMD64=-openvino
ARG ML_VARIANT_ARM64=

FROM ghcr.io/immich-app/immich-machine-learning:${IMMICH_ML_VERSION}${ML_VARIANT_AMD64} AS ml-amd64
FROM ghcr.io/immich-app/immich-machine-learning:${IMMICH_ML_VERSION}${ML_VARIANT_ARM64} AS ml-arm64
FROM ml-${TARGETARCH} AS ml

FROM docker.io/valkey/valkey:${VALKEY_VERSION} AS valkey

FROM ghcr.io/immich-app/postgres:${PG_MAJOR}-vectorchord${VECTORCHORD_VERSION} AS postgres-vchord
FROM ghcr.io/immich-app/postgres:${PG_MAJOR}-vectorchord${VECTORCHORD_VERSION}-upgrade AS postgres-vchord-upgrade

# =============================================================================
# Shared base: Immich Server + ML + Valkey + PostgreSQL ${PG_MAJOR} (no upgrade)
# =============================================================================
FROM ghcr.io/immich-app/immich-server:${IMMICH_VERSION} AS base-pg

ARG TARGETARCH
ARG PG_MAJOR=19
ARG ML_VARIANT_AMD64=-openvino
ARG ML_VARIANT_ARM64=
ARG DEBIAN_FRONTEND=noninteractive

# Ensure PostgreSQL and Python binaries are on PATH alongside Immich server binaries
ENV PG_MAJOR=${PG_MAJOR} \
    PGDATA=/var/lib/postgresql/data \
    POSTGRES_INITDB_ARGS="--data-checksums" \
    DB_STORAGE_TYPE=SSD \
    DB_HOSTNAME=127.0.0.1 \
    DB_PORT=5432 \
    DB_USERNAME=postgres \
    DB_DATABASE_NAME=immich \
    REDIS_HOSTNAME=127.0.0.1 \
    REDIS_PORT=6379 \
    IMMICH_PORT=2283 \
    IMMICH_ML_PORT=3003 \
    MACHINE_LEARNING_CACHE_FOLDER=/cache \
    IMMICH_DISABLE_ML=false \
    IMMICH_AIO_TARGETARCH=${TARGETARCH} \
    IMMICH_AIO_ML_VARIANT_AMD64=${ML_VARIANT_AMD64} \
    IMMICH_AIO_ML_VARIANT_ARM64=${ML_VARIANT_ARM64} \
    PATH="/usr/lib/postgresql/${PG_MAJOR}/bin:/usr/local/bin:${PATH}"

# 1. Install PostgreSQL ${PG_MAJOR} + runtime dependencies (all Debian 13 Trixie)
RUN set -eux; \
    # Base immich-server removes ca-certificates; install it first so the HTTPS PGDG repo refreshes cleanly
    apt-get update -o Acquire::https::Verify-Peer=false; \
    apt-get install -y --no-install-recommends ca-certificates curl; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      locales \
      libcap2 \
      libgomp1 \
      libssl3 \
      libsystemd0 \
      libzstd1 \
      postgresql-client-common \
      postgresql-common \
      "postgresql-${PG_MAJOR}"; \
    # Generate en_US.UTF-8 locale for PostgreSQL initdb
    sed -i 's/# en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen; \
    locale-gen; \
    # Remove default Debian cluster created during apt install so PGDATA stays clean
    pg_dropcluster --stop "${PG_MAJOR}" main || true; \
    rm -rf /var/lib/postgresql/data "/var/lib/postgresql/${PG_MAJOR}"; \
    mkdir -p /var/lib/postgresql/data /var/run/postgresql /etc/postgresql /var/postgresql-conf-tpl; \
    chown -R postgres:postgres /var/lib/postgresql /var/run/postgresql; \
    chmod 1777 /etc/postgresql /var/run/postgresql; \
    # Create unprivileged valkey user and runtime directory (separate from Immich /data)
    groupadd -r valkey || true; \
    useradd -r -g valkey -d /var/lib/valkey -s /usr/sbin/nologin valkey || true; \
    mkdir -p /var/lib/valkey /cache /data; \
    chown -R valkey:valkey /var/lib/valkey; \
    apt-get clean; \
    rm -rf /var/lib/apt/lists/*

# 2. Bundle VectorChord & pgvector extensions from Immich's official multi-arch Postgres image
COPY --from=postgres-vchord /usr/lib/postgresql/${PG_MAJOR}/lib/vchord.so /usr/lib/postgresql/${PG_MAJOR}/lib/vchord.so
COPY --from=postgres-vchord /usr/share/postgresql/${PG_MAJOR}/extension/vchord* /usr/share/postgresql/${PG_MAJOR}/extension/
COPY --from=postgres-vchord /usr/lib/postgresql/${PG_MAJOR}/lib/vector.so /usr/lib/postgresql/${PG_MAJOR}/lib/vector.so
COPY --from=postgres-vchord /usr/share/postgresql/${PG_MAJOR}/extension/vector* /usr/share/postgresql/${PG_MAJOR}/extension/

# 3. Bundle Valkey 9 binaries (same Debian 13 Trixie ABI)
COPY --from=valkey /usr/local/bin/valkey-server /usr/local/bin/valkey-server
COPY --from=valkey /usr/local/bin/valkey-cli /usr/local/bin/valkey-cli
RUN ln -sf /usr/local/bin/valkey-server /usr/local/bin/redis-server && \
    ln -sf /usr/local/bin/valkey-cli /usr/local/bin/redis-cli

# 4. Bundle Python 3.13 + Immich Machine Learning (OpenVINO on amd64, NEON CPU on arm64)
COPY --from=ml /usr/local/bin/python* /usr/local/bin/
COPY --from=ml /usr/local/lib/python3.13 /usr/local/lib/python3.13
COPY --from=ml /usr/local/lib/libpython3* /usr/local/lib/
COPY --from=ml /opt/venv /opt/venv
COPY --from=ml /usr/src/immich_ml /usr/src/immich_ml
COPY --from=ml /usr/src/healthcheck.py /usr/src/ml-healthcheck.py
RUN ldconfig /usr/local/lib

# 5. Copy Immich PostgreSQL configuration templates & all-in-one supervisor scripts
COPY config/postgresql.ssd.conf config/postgresql.hdd.conf /var/postgresql-conf-tpl/
COPY scripts/entrypoint.sh /usr/local/bin/immich-aio-entrypoint.sh
COPY scripts/healthcheck.sh /usr/local/bin/immich-aio-healthcheck.sh
RUN chmod +x /usr/local/bin/immich-aio-entrypoint.sh /usr/local/bin/immich-aio-healthcheck.sh

# Sanity-check bundled binaries at build time
RUN valkey-server --version && \
    postgres --version && \
    /opt/venv/bin/python3 -c "import onnxruntime as ort; print('ORT providers:', ort.get_available_providers())"

VOLUME ["/data", "/var/lib/postgresql/data", "/cache"]
EXPOSE 2283

HEALTHCHECK --interval=30s --timeout=10s --start-period=120s --retries=5 \
    CMD /usr/local/bin/immich-aio-healthcheck.sh

ENTRYPOINT ["tini", "--", "/usr/local/bin/immich-aio-entrypoint.sh"]
CMD []

# =============================================================================
# Intermediary upgrade target (--target upgrade):
# Adds PostgreSQL 14-18 server binaries + extensions + major-upgrade.sh to
# automatically upgrade an existing PG 14-18 cluster to PG ${PG_MAJOR} in-place.
# =============================================================================
FROM base-pg AS upgrade

ARG PG_MAJOR=19
ARG UPGRADABLE_MAJORS="14 15 16 17 18"
ARG DEBIAN_FRONTEND=noninteractive

# Install older PostgreSQL server packages natively on Debian 13 Trixie for pg_upgrade
RUN set -eux; \
    apt-get update; \
    pkgs=""; \
    for major in ${UPGRADABLE_MAJORS}; do \
      pkgs="${pkgs} postgresql-${major}"; \
    done; \
    apt-get install -y --no-install-recommends ${pkgs}; \
    for major in ${UPGRADABLE_MAJORS}; do \
      pg_dropcluster --stop "${major}" main || true; \
      rm -rf "/var/lib/postgresql/${major}"; \
    done; \
    apt-get clean; \
    rm -rf /var/lib/apt/lists/*

# Copy matching VectorChord & pgvector binaries for PG 14-18 from Immich's official -upgrade image
# so pg_upgrade can start the old cluster and cleanly drop vchord/vectors before transferring data
RUN --mount=type=bind,from=postgres-vchord-upgrade,source=/usr/lib/postgresql,target=/mnt/pg-lib \
    --mount=type=bind,from=postgres-vchord-upgrade,source=/usr/share/postgresql,target=/mnt/pg-share \
    set -eux; \
    for major in ${UPGRADABLE_MAJORS}; do \
      cp -a "/mnt/pg-lib/${major}/lib/vchord.so" "/usr/lib/postgresql/${major}/lib/vchord.so"; \
      cp -a "/mnt/pg-share/${major}/extension"/vchord* "/usr/share/postgresql/${major}/extension/"; \
      cp -a "/mnt/pg-lib/${major}/lib/vector.so" "/usr/lib/postgresql/${major}/lib/vector.so"; \
      cp -a "/mnt/pg-share/${major}/extension"/vector* "/usr/share/postgresql/${major}/extension/"; \
    done

COPY scripts/major-upgrade.sh /usr/local/bin/major-upgrade.sh
RUN chmod +x /usr/local/bin/major-upgrade.sh

# =============================================================================
# Default production target (standard):
# Slim PostgreSQL ${PG_MAJOR} image without older upgrade binaries.
# =============================================================================
FROM base-pg AS standard
