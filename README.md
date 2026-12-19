# Immich All-in-One

A single multi-architecture (`linux/amd64` + `linux/arm64`) Docker container that bundles the full [Immich](https://github.com/immich-app/immich) stack into one drop-in service for `docker-compose.yaml`:

- **Immich Server** (`ghcr.io/immich-app/immich-server:release` — v4+) — API, Web UI, background workers, CLI (`immich-admin`), plugins, `jellyfin-ffmpeg`, `libvips`, `ImageMagick`, and geodata
- **Immich Machine Learning** (`ghcr.io/immich-app/immich-machine-learning:release`) — CLIP Smart Search, InsightFace facial recognition, and PaddleOCR
  - `linux/amd64`: **OpenVINO** variant (Intel GPU acceleration via `/dev/dri`, with automatic CPU fallback)
  - `linux/arm64`: **CPU/NEON** variant (ONNX Runtime ARM64 SIMD + `libmimalloc`)
- **Valkey 9** (`docker.io/valkey/valkey:9`) — Redis-compatible queue & pub/sub store
- **PostgreSQL 19 + VectorChord 1.5.0 + pgvector 0.8.7** — Built on Debian 13 (Trixie) with Immich's official SSD/HDD tuning templates and data checksums enabled (`--data-checksums`)

All services start in dependency order (PostgreSQL → Valkey → Machine Learning → Immich Server), run under `tini`, share an integrated healthcheck, and shut down in reverse order (`immich-server` & `immich-machine-learning` → `valkey` → `postgres` via `pg_ctl -m fast`) to protect database integrity.

---

## Quick Start

1. Download [`docker-compose.yaml`](docker-compose.yaml) and [`.env.example`](.env.example):
   ```bash
   cp .env.example .env
   # Edit .env to set a strong DB_PASSWORD and your TZ / storage paths
   ```
2. Start the container:
   ```bash
   docker compose up -d
   ```
3. Open Immich at `http://<your-host>:2283`.

### Minimal `docker-compose.yaml` snippet

You can drop this single service directly into your existing `docker-compose.yaml`:

```yaml
services:
  immich:
    container_name: immich
    image: ghcr.io/val3nt33n/immich-all-in-one:latest
    ports:
      - "2283:2283"
    volumes:
      - ./library:/data
      - ./postgres:/var/lib/postgresql/data
      - immich-model-cache:/cache
      - /etc/localtime:/etc/localtime:ro
    environment:
      TZ: America/Los_Angeles
      DB_PASSWORD: changeme_alphanumeric_only
      DB_STORAGE_TYPE: SSD # SSD or HDD
    # Uncomment on Intel Twin Lake N150 / Intel iGPU hosts:
    # devices:
    #   - /dev/dri:/dev/dri
    shm_size: 256mb
    stop_grace_period: 30s
    restart: always

volumes:
  immich-model-cache:
```

> **Important:** Keep `/var/lib/postgresql/data` on local Linux storage (SSD/HDD) or a Docker named volume — never on NFS/SMB or Windows/VM shared folders.

---

## Upgrading from v3 (PostgreSQL 17) to v4 (PostgreSQL 19)

Following the official [Immich v4 Migration Guide](https://immich.app/blog/v4-migration), an intermediary upgrade container (`:v4-upgrade` / `:pg19-upgrade`) is published to upgrade existing PostgreSQL 14–18 databases to PostgreSQL 19 in-place using `pg_upgrade`:

1. **(Recommended) Back up your existing database** while v3 is running:
   ```bash
   docker exec immich pg_dumpall --clean --if-exists --username=postgres | gzip > immich-v3-pg17-backup.sql.gz
   ```
2. **Stop the existing v3 container:**
   ```bash
   docker compose down
   ```
3. **Run the intermediary upgrade container once:**
   Temporarily set your image tag in `docker-compose.yaml` (or `.env` via `IMMICH_AIO_VERSION=v4-upgrade`) to:
   ```yaml
   image: ghcr.io/val3nt33n/immich-all-in-one:v4-upgrade
   ```
   Then start it and watch the upgrade logs:
   ```bash
   docker compose pull && docker compose up -d
   docker logs -f immich
   ```
   The container automatically:
   - Detects your existing PostgreSQL 17 cluster in `/var/lib/postgresql/data/17` (or root `/var/lib/postgresql/data`)
   - Drops `vchord` / `vectors` on the old cluster (Immich v4 recreates `vchord` automatically on startup)
   - Runs `pg_upgrade` (`--copy-file-range`, falling back to `--copy`) into `/var/lib/postgresql/data/19` while preserving encoding, locale, and data checksums
   - Archives the old cluster safely to `/var/lib/postgresql/data/17.bak` for rollback
   - Boots PostgreSQL 19, Valkey 9, ML v4, and Immich Server v4 so schema migrations complete
4. **Verify Immich v4 is healthy** (`docker ps` shows `healthy`, web UI loads, and your photos/albums/people are intact).
5. **Switch to the regular PostgreSQL 19 image (without upgrade binaries):**
   Change the image tag back to `ghcr.io/val3nt33n/immich-all-in-one:latest` (or `v4`) and recreate the container:
   ```bash
   docker compose pull && docker compose up -d
   ```
6. **Optional cleanup:** Once you are satisfied with the upgrade, you may delete `./postgres/17.bak` to reclaim disk space.

> **Other Immich v4 notes (see [immich.app/blog/v4-migration](https://immich.app/blog/v4-migration)):**
> - **Mobile app:** Update mobile apps to v3 or v4 (v2 mobile apps are no longer supported by Immich v4).
> - **`/cache` volume:** Already mounted in `docker-compose.yaml`; Immich v4 shares `/cache` for both ML models and server caches (e.g. reverse geocoding).
> - **Helmet headers:** Enabled by default (`IMMICH_HELMET_FILE=true`). Set `IMMICH_HELMET_FILE=false` or supply a custom config if you embed Immich in an iframe or use custom map tile hosts.
> - **Safety guard:** If you pull `:latest` (PostgreSQL 19) directly against an un-upgraded PostgreSQL 17 volume, the container will safely refuse to start and instruct you to run `:v4-upgrade` first rather than initializing an empty database.

---

## Hardware Acceleration Guide

This multi-arch image automatically serves the right build for your target hardware:

### 1. Intel Twin Lake N150 (`linux/amd64`)

See [`examples/docker-compose.intel-n150.yaml`](examples/docker-compose.intel-n150.yaml).

- **Video Transcoding (Intel QuickSync / VA-API + OpenCL HDR Tone Mapping):**
  - The `amd64` image includes `jellyfin-ffmpeg`, Intel's `iHD` media driver, and Intel's OpenCL compute runtime (`intel-opencl-icd`, `intel-igc-core-2`, `libigdgmm12`).
  - Pass `/dev/dri:/dev/dri` in `docker-compose.yaml`.
  - In the Immich Web UI go to **Administration → Settings → Video Transcoding Settings → Hardware Acceleration** and select **QuickSync** (or **VA-API**).
- **Machine Learning (Intel OpenVINO on Xe-LP iGPU):**
  - The `amd64` image bundles Immich's **OpenVINO** ML backend (`OpenVINOExecutionProvider`).
  - When `/dev/dri:/dev/dri` is mounted, `immich-machine-learning` automatically detects the Intel N150 iGPU (`GPU.0`) and caches compiled kernels in `/cache/jit/neo`.
  - If `/dev/dri` is not mounted (or on non-Intel x86_64 hosts), OpenVINO automatically falls back to `CPU`.
- **Google Coral Edge TPU note:** Immich does not support Google Coral Edge TPU (INT8 TFLite / ~8 MB SRAM cannot run Immich's ONNX FP16/FP32 models); use the N150 iGPU via OpenVINO for Immich and keep the Coral TPU for workloads like Frigate.
- **Verification on your Intel N150 host:**
  ```bash
  # Verify OpenVINO sees the Intel iGPU
  docker exec immich /opt/venv/bin/python3 -c \
    "import onnxruntime as ort; print(ort.get_available_providers()); print(ort.capi._pybind_state.get_available_openvino_device_ids())"
  # Expected: ['OpenVINOExecutionProvider', 'CPUExecutionProvider'] and ['CPU', 'GPU'] (or GPU.0)

  # Verify Intel QuickSync / VA-API devices are visible to ffmpeg
  docker exec immich ls -la /dev/dri
  ```

### 2. Radxa Dragon Q6A — Qualcomm QCS6490 (`linux/arm64`)

See [`examples/docker-compose.radxa-q6a.yaml`](examples/docker-compose.radxa-q6a.yaml).

- **What's bundled on `linux/arm64`:**
  - Native ARM64 builds of Immich Server, Valkey 9, PostgreSQL 19 + VectorChord 1.5.0 + pgvector 0.8.7, and Immich Machine Learning with ONNX Runtime ARM64 NEON/SIMD optimizations and `libmimalloc`.
- **Why QCS6490 uses CPU for ML & transcoding in Immich:**
  - **Adreno 643 GPU:** Immich's ARM GPU ML backend (`armnn`) is ARM Mali-only (`libmali.so`); Immich has no Adreno OpenCL/Vulkan ML or transcoding backend.
  - **Hexagon V68 NPU (HTP):** Supports integer-only (INT8/INT16) QNN graphs; Immich's CLIP, InsightFace, and PaddleOCR models are FP32/FP16 ONNX models and `immich-machine-learning` does not include a Qualcomm QNN execution provider.
  - **Qualcomm Venus Video Engine (V4L2 M2M):** VA-API is not supported on QCS6490, `jellyfin-ffmpeg` does not support Qualcomm hardware transcoding, and raw FFmpeg `v4l2m2m` hangs on QCS6490 Venus (`VIDIOC_G_FMT`).
- **Recommended tuning on Dragon Q6A:**
  - Leave **Hardware Acceleration** set to **Disabled (CPU)** and set **Transcoding Policy** to **Transcode only when required** so modern clients Direct Play without transcoding.
  - Use `MACHINE_LEARNING_REQUEST_THREADS=4` (matching the QCS6490's 4× Cortex-A78 performance cores) to keep the system responsive during bulk imports.

---

## Configuration

### Volumes

| Container Path | Purpose | Required |
| --- | --- | --- |
| `/data` | Immich photo/video library (`UPLOAD_LOCATION`) | Yes |
| `/var/lib/postgresql/data` | PostgreSQL 19 cluster data (local storage only) | Yes |
| `/cache` | Shared cache for Immich v4 server & ML models / OpenVINO JIT | Recommended |

### Environment Variables

All standard [Immich environment variables](https://docs.immich.app/install/environment-variables) (including Immich v4 `IMMICH_CONFIG_*` overrides) work out of the box. Internal defaults are preconfigured for single-container operation:

| Variable | Default | Description |
| --- | --- | --- |
| `DB_USERNAME` | `postgres` | PostgreSQL superuser name (also supports `DB_USERNAME_FILE`) |
| `DB_PASSWORD` | `postgres` | PostgreSQL password — **change this** (alphanumeric `A-Za-z0-9` recommended; supports `DB_PASSWORD_FILE`) |
| `DB_DATABASE_NAME` | `immich` | PostgreSQL database name |
| `DB_STORAGE_TYPE` | `SSD` | PostgreSQL tuning profile: `SSD` or `HDD` |
| `POSTGRES_INITDB_ARGS` | `--data-checksums` | Extra flags passed to `initdb` on first initialization |
| `IGNORE_DATABASE_FSTYPE` | `false` | Bypass filesystem safety check (not recommended) |
| `REDIS_PASSWORD` | *(empty)* | Optional Valkey password (supports `REDIS_PASSWORD_FILE`) |
| `IMMICH_PORT` | `2283` | Port Immich Server listens on inside the container |
| `IMMICH_ML_PORT` | `3003` | Internal loopback port for `immich-machine-learning` |
| `IMMICH_DISABLE_ML` | `false` | Set `true` to disable bundled ML (e.g., when using remote ML) |
| `TZ` | `Etc/UTC` | Container timezone |

> The entrypoint automatically maps `immich-machine-learning`, `redis`, and `database` to `127.0.0.1` in `/etc/hosts`, so Immich's default ML URL (`http://immich-machine-learning:3003`) works without any manual UI configuration.

---

## Building Locally

```bash
# Default build (standard PostgreSQL 19 without upgrade binaries)
docker build -t immich-all-in-one:local .

# Build intermediary PostgreSQL 14-18 -> 19 upgrade image
docker build --target upgrade -t immich-all-in-one:v4-upgrade .

# Build CPU-only variant on amd64 (skip OpenVINO)
docker build --build-arg ML_VARIANT_AMD64= -t immich-all-in-one:cpu .
```

## Automated Weekly Rebuilds

The [main GitHub Actions workflow](.github/workflows/build.yml) runs automatically **every Sunday at 06:00 UTC** (`cron: "0 6 * * 0"`), as well as on pushes to `main` and manual triggers (`workflow_dispatch`):

- Always builds the slim **PostgreSQL 19 `standard` target** (no old PG upgrade binaries).
- Dynamically resolves the latest stable upstream **Immich** release (`release`), **Machine Learning** (`amd64` OpenVINO + `arm64` CPU), **Valkey 9**, and **VectorChord** (from `immich-app/base-images/postgres/versions.yaml`).
- Builds natively for `linux/amd64` and `linux/arm64` with `pull: true` (and `no-cache: true` on scheduled runs so Debian/PostgreSQL security patches are included).
- Publishes multi-arch tags to `ghcr.io/val3nt33n/immich-all-in-one`:
  - `:latest` — latest stable Immich + PostgreSQL 19 build
  - `:v4` (major track) — tracks the resolved upstream Immich major version
  - `:v4.x.y` (exact upstream release) — pinned tag matching the bundled Immich version

The separate [upgrade workflow](.github/workflows/build-upgrade.yml) builds the intermediary `:v4-upgrade` / `:pg19-upgrade` image on demand via `workflow_dispatch`.

To pull a new weekly build on your host:

```bash
docker compose pull && docker compose up -d
```

## Useful Commands

```bash
# Check overall health (PostgreSQL + checksums, Valkey, ML, and Immich Server)
docker exec immich /usr/local/bin/immich-aio-healthcheck.sh

# Run Immich Admin CLI
docker exec -it immich immich-admin --help

# Create a logical SQL backup of the bundled PostgreSQL database
docker exec immich pg_dumpall --clean --if-exists --username=postgres | gzip > immich-db-backup.sql.gz
```
