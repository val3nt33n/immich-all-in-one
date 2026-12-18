# Immich All-in-One

A single multi-architecture (`linux/amd64` + `linux/arm64`) Docker container that bundles the full [Immich](https://github.com/immich-app/immich) stack into one drop-in service for `docker-compose.yaml`:

- **Immich Server** (`ghcr.io/immich-app/immich-server:v3`) — API, Web UI, background workers, CLI (`immich-admin`), plugins, `jellyfin-ffmpeg`, `libvips`, `ImageMagick`, and geodata
- **Immich Machine Learning** (`ghcr.io/immich-app/immich-machine-learning:v3`) — CLIP Smart Search, InsightFace facial recognition, and PaddleOCR
  - `linux/amd64`: **OpenVINO** variant (Intel GPU acceleration via `/dev/dri`, with automatic CPU fallback)
  - `linux/arm64`: **CPU/NEON** variant (ONNX Runtime ARM64 SIMD + `libmimalloc`)
- **Valkey 9** (`docker.io/valkey/valkey:9`) — Redis-compatible queue & pub/sub store
- **PostgreSQL 17 + VectorChord 1.5.0 + pgvector 0.8.7** — Built on Debian 13 (Trixie) with Immich's official SSD/HDD tuning templates and data checksums enabled (`--data-checksums`)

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
  - Native ARM64 builds of Immich Server, Valkey 9, PostgreSQL 17 + VectorChord 1.5.0 + pgvector 0.8.7, and Immich Machine Learning with ONNX Runtime ARM64 NEON/SIMD optimizations and `libmimalloc`.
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
| `/var/lib/postgresql/data` | PostgreSQL 17 cluster data (local storage only) | Yes |
| `/cache` | Downloaded ML models & OpenVINO JIT cache | Recommended |

### Environment Variables

All standard [Immich environment variables](https://docs.immich.app/install/environment-variables) work out of the box. Internal defaults are preconfigured for single-container operation:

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
| `MACHINE_LEARNING_MODEL_REVISION` | `v2` | Immich ML model revision (matches Immich v3 default) |
| `TZ` | `Etc/UTC` | Container timezone |

> The entrypoint automatically maps `immich-machine-learning`, `redis`, and `database` to `127.0.0.1` in `/etc/hosts`, so Immich's default ML URL (`http://immich-machine-learning:3003`) works without any manual UI configuration.

---

## Building Locally

```bash
# Default build for host architecture (OpenVINO ML on amd64, NEON CPU ML on arm64)
docker build -t immich-all-in-one:local .

# Pin a specific Immich version
docker build \
  --build-arg IMMICH_VERSION=v3.4.2 \
  --build-arg IMMICH_ML_VERSION=v3 \
  -t immich-all-in-one:v3.4.2 .

# Build CPU-only variant on amd64 (skip OpenVINO)
docker build --build-arg ML_VARIANT_AMD64= -t immich-all-in-one:cpu .
```

## Automated Weekly Rebuilds

The [GitHub Actions workflow](.github/workflows/build.yml) runs automatically **every Sunday at 06:00 UTC** (`cron: "0 6 * * 0"`), as well as on pushes to `main` and manual triggers (`workflow_dispatch`):

- Dynamically resolves the latest stable upstream **Immich** release (`release`), **Machine Learning** (`amd64` OpenVINO + `arm64` CPU), **Valkey 9**, and **VectorChord** (from `immich-app/base-images/postgres/versions.yaml`).
- Builds natively for `linux/amd64` and `linux/arm64` with `pull: true` (and `no-cache: true` on scheduled runs so Debian/PostgreSQL security patches are included).
- Publishes multi-arch tags to `ghcr.io/val3nt33n/immich-all-in-one`:
  - `:latest` — latest stable build
  - `:v3` (major track) — tracks the resolved upstream Immich major version
  - `:v3.4.3` (exact upstream release) — pinned tag matching the bundled Immich version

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
