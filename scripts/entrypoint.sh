#!/usr/bin/env bash
set -Eeuo pipefail

# If the user explicitly passed a custom command (e.g. bash, immich-admin), exec it directly
if [[ $# -gt 0 ]]; then
  exec "$@"
fi

log()  { printf '[immich-aio] %s %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"; }
warn() { printf '[immich-aio] %s WARN: %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*" >&2; }
die()  { printf '[immich-aio] %s ERROR: %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 1. Load environment variables and optional *_FILE secrets
# ---------------------------------------------------------------------------
read_file_env() {
  local var_name="$1"
  local file_var="${var_name}_FILE"
  if [[ -n "${!file_var:-}" && -f "${!file_var}" ]]; then
    export "$var_name"="$(< "${!file_var}")"
    unset "$file_var"
  fi
}

read_file_env "DB_USERNAME"
read_file_env "DB_PASSWORD"
read_file_env "DB_DATABASE_NAME"
read_file_env "POSTGRES_USER"
read_file_env "POSTGRES_PASSWORD"
read_file_env "POSTGRES_DB"
read_file_env "REDIS_PASSWORD"

# Support both Immich DB_* and PostgreSQL POSTGRES_* variable conventions
export DB_USERNAME="${DB_USERNAME:-${POSTGRES_USER:-postgres}}"
export DB_PASSWORD="${DB_PASSWORD:-${POSTGRES_PASSWORD:-postgres}}"
export DB_DATABASE_NAME="${DB_DATABASE_NAME:-${POSTGRES_DB:-immich}}"
export POSTGRES_USER="${DB_USERNAME}"
export POSTGRES_PASSWORD="${DB_PASSWORD}"
export POSTGRES_DB="${DB_DATABASE_NAME}"

export DB_HOSTNAME="${DB_HOSTNAME:-127.0.0.1}"
export DB_PORT="${DB_PORT:-5432}"
export REDIS_HOSTNAME="${REDIS_HOSTNAME:-127.0.0.1}"
export REDIS_PORT="${REDIS_PORT:-6379}"
export IMMICH_PORT="${IMMICH_PORT:-2283}"
export IMMICH_ML_PORT="${IMMICH_ML_PORT:-3003}"
export DB_STORAGE_TYPE="${DB_STORAGE_TYPE:-SSD}"
export PG_MAJOR="${PG_MAJOR:-19}"
export PGDATA_ROOT="${PGDATA:-/var/lib/postgresql/data}"

# Ensure default upstream service hostnames resolve locally inside the single container
if [[ -w /etc/hosts ]]; then
  for host_alias in immich-machine-learning redis database; do
    if ! grep -Eq "(^|[[:space:]])${host_alias}([[:space:]]|$)" /etc/hosts; then
      printf '127.0.0.1 %s\n' "$host_alias" >> /etc/hosts
    fi
  done
else
  warn "/etc/hosts is not writable; ensure immich-machine-learning URL points to http://127.0.0.1:${IMMICH_ML_PORT}"
fi

# ---------------------------------------------------------------------------
# 2. Prepare PostgreSQL cluster (filesystem check, optional major upgrade, initdb)
# ---------------------------------------------------------------------------
fsdir="$PGDATA_ROOT"
until [[ -d "$fsdir" ]]; do fsdir="$(dirname "$fsdir")"; done
fstype="$(stat -f -c %T "$fsdir" 2>/dev/null || echo unknown)"

case "$fstype" in
  ext2/ext3|ext4|xfs|btrfs|zfs|f2fs|tmpfs) ;;
  overlayfs|overlay)
    warn "PGDATA (${PGDATA_ROOT}) is on '${fstype}'. Mount a persistent local volume to /var/lib/postgresql/data in production!"
    ;;
  *)
    if [[ "${IGNORE_DATABASE_FSTYPE,,}" != "true" ]]; then
      die "PGDATA (${PGDATA_ROOT}) is on '${fstype}', which is unsafe for PostgreSQL. Use local Linux storage or a named Docker volume (or set IGNORE_DATABASE_FSTYPE=true at your own risk)."
    fi
    warn "Proceeding on potentially unsafe filesystem '${fstype}' because IGNORE_DATABASE_FSTYPE=true"
    ;;
esac

# Target cluster path: keep an existing PG_MAJOR cluster in place, otherwise use $PGDATA_ROOT/$PG_MAJOR
if [[ -s "${PGDATA_ROOT}/PG_VERSION" && "$(tr -d '[:space:]' < "${PGDATA_ROOT}/PG_VERSION")" == "${PG_MAJOR}" ]]; then
  export PGDATA="${PGDATA_ROOT}"
elif [[ -s "${PGDATA_ROOT}/${PG_MAJOR}/PG_VERSION" ]]; then
  export PGDATA="${PGDATA_ROOT}/${PG_MAJOR}"
else
  export PGDATA="${PGDATA_ROOT}/${PG_MAJOR}"
fi

mkdir -p "${PGDATA_ROOT}" /var/run/postgresql /etc/postgresql /var/lib/valkey "${MACHINE_LEARNING_CACHE_FOLDER:-/cache}" /data
chown postgres:postgres "${PGDATA_ROOT}" /var/run/postgresql
chown -R valkey:valkey /var/lib/valkey

# In the -upgrade image variant, automatically upgrade any older cluster (PG 14-18) into $PGDATA
if [[ -x /usr/local/bin/major-upgrade.sh ]]; then
  /usr/local/bin/major-upgrade.sh
fi

# Guard against silently creating an empty PG ${PG_MAJOR} cluster next to an un-upgraded older cluster
if [[ ! -s "${PGDATA}/PG_VERSION" ]]; then
  for candidate in "${PGDATA_ROOT}" "${PGDATA_ROOT}"/[0-9][0-9] /var/lib/postgresql/[0-9][0-9]/docker{,/[0-9][0-9]}; do
    if [[ -s "${candidate}/PG_VERSION" ]]; then
      found_ver="$(tr -d '[:space:]' < "${candidate}/PG_VERSION")"
      die "Found PostgreSQL ${found_ver} data in ${candidate}, but this container runs PostgreSQL ${PG_MAJOR}. To upgrade in-place, temporarily run the intermediary ':v4-upgrade' image first, then switch back to ':latest'."
    fi
  done
  leftovers="$(find "${PGDATA_ROOT}" -mindepth 1 -maxdepth 1 ! -name lost+found ! -name "${PG_MAJOR}" ! -name '*.bak' -printf ' %f' 2>/dev/null || true)"
  if [[ -n "$leftovers" ]]; then
    die "${PGDATA_ROOT} has no PostgreSQL ${PG_MAJOR} cluster, but is not empty:${leftovers}. Check your volume mount."
  fi
fi

if [[ -s "${PGDATA}/PG_VERSION" ]]; then
  existing_ver="$(tr -d '[:space:]' < "${PGDATA}/PG_VERSION")"
  if [[ "$existing_ver" != "${PG_MAJOR}" ]]; then
    die "Found PostgreSQL ${existing_ver} data in ${PGDATA}, but this container runs PostgreSQL ${PG_MAJOR}. Temporarily run the intermediary ':v4-upgrade' image first."
  fi
fi

mkdir -p "${PGDATA}"
chown -R postgres:postgres "${PGDATA}" /var/run/postgresql
chmod 700 "${PGDATA}"

case "${DB_STORAGE_TYPE^^}" in
  SSD|HDD)
    log "Configuring PostgreSQL for ${DB_STORAGE_TYPE^^} storage"
    cp --preserve=mode "/var/postgresql-conf-tpl/postgresql.${DB_STORAGE_TYPE,,}.conf" /etc/postgresql/postgresql.conf
    sed -i "s@##PGDATA@${PGDATA}@g" /etc/postgresql/postgresql.conf
    ;;
  *)
    die "DB_STORAGE_TYPE must be 'SSD' or 'HDD' (got '${DB_STORAGE_TYPE}')"
    ;;
esac

PG_INIT_REQUIRED=false
if [[ ! -s "${PGDATA}/PG_VERSION" ]]; then
  PG_INIT_REQUIRED=true
  log "Initializing new PostgreSQL ${PG_MAJOR} database cluster in ${PGDATA}..."
  pwfile="$(mktemp)"
  chmod 600 "$pwfile"
  printf '%s' "${POSTGRES_PASSWORD}" > "$pwfile"
  chown postgres:postgres "$pwfile"

  # shellcheck disable=SC2086
  runuser -u postgres -- "/usr/lib/postgresql/${PG_MAJOR}/bin/initdb" \
    --username="${POSTGRES_USER}" \
    --pwfile="$pwfile" \
    --encoding=UTF8 \
    --locale=en_US.UTF-8 \
    --auth-host=scram-sha-256 \
    --auth-local=trust \
    ${POSTGRES_INITDB_ARGS:-} \
    -D "${PGDATA}"

  rm -f "$pwfile"
fi

# ---------------------------------------------------------------------------
# 3. Managed service lifecycle & ordered graceful shutdown
# ---------------------------------------------------------------------------
SHUTTING_DOWN=false
PG_PID=""
VALKEY_PID=""
ML_PID=""
SERVER_PID=""

stop_pid() {
  local name="$1"
  local pid="$2"
  local timeout="${3:-15}"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    log "Stopping ${name} (PID ${pid})..."
    pkill -TERM -P "$pid" 2>/dev/null || true
    kill -TERM "$pid" 2>/dev/null || true
    local waited=0
    while kill -0 "$pid" 2>/dev/null && (( waited < timeout )); do
      sleep 1
      waited=$((waited + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
      warn "${name} did not exit after ${timeout}s; sending SIGKILL"
      pkill -KILL -P "$pid" 2>/dev/null || true
      kill -KILL "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || true
  fi
}

shutdown_all() {
  if [[ "$SHUTTING_DOWN" == "true" ]]; then
    return
  fi
  SHUTTING_DOWN=true
  log "Received shutdown signal; stopping services in reverse dependency order..."

  # 1. Stop Immich Server and Machine Learning first so DB transactions finish cleanly
  stop_pid "immich-server" "$SERVER_PID" 15
  stop_pid "immich-machine-learning" "$ML_PID" 10

  # 2. Stop Valkey gracefully
  stop_pid "valkey" "$VALKEY_PID" 10

  # 3. Stop PostgreSQL LAST with fast shutdown so WAL is flushed cleanly
  if [[ -n "$PG_PID" ]] && kill -0 "$PG_PID" 2>/dev/null; then
    log "Stopping PostgreSQL gracefully (pg_ctl -m fast)..."
    runuser -u postgres -- "/usr/lib/postgresql/${PG_MAJOR}/bin/pg_ctl" -D "${PGDATA}" -m fast -w -t 20 stop || \
      stop_pid "postgres" "$PG_PID" 15
    wait "$PG_PID" 2>/dev/null || true
  fi

  log "All services stopped cleanly."
}

trap 'shutdown_all; exit 0' SIGTERM SIGINT SIGQUIT

# ---------------------------------------------------------------------------
# 4. Start PostgreSQL and wait until ready
# ---------------------------------------------------------------------------
log "Starting PostgreSQL ${PG_MAJOR} on ${DB_HOSTNAME}:${DB_PORT}..."
runuser -u postgres -- "/usr/lib/postgresql/${PG_MAJOR}/bin/postgres" \
  -D "${PGDATA}" \
  -p "${DB_PORT}" \
  -c config_file=/etc/postgresql/postgresql.conf &
PG_PID=$!

for i in $(seq 1 60); do
  if ! kill -0 "$PG_PID" 2>/dev/null; then
    die "PostgreSQL exited unexpectedly during startup."
  fi
  if runuser -u postgres -- pg_isready -h 127.0.0.1 -p "${DB_PORT}" -U "${POSTGRES_USER}" -d postgres >/dev/null 2>&1; then
    break
  fi
  if (( i == 60 )); then
    die "Timed out waiting for PostgreSQL to become ready."
  fi
  sleep 1
done

if [[ "$PG_INIT_REQUIRED" == "true" ]]; then
  if [[ "${POSTGRES_DB}" != "postgres" ]]; then
    log "Creating database '${POSTGRES_DB}'..."
    runuser -u postgres -- env PGPASSWORD="${POSTGRES_PASSWORD}" \
      psql -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "${DB_PORT}" -U "${POSTGRES_USER}" -d postgres \
      -c "CREATE DATABASE \"${POSTGRES_DB}\";"
  fi
fi
log "PostgreSQL is ready."

# ---------------------------------------------------------------------------
# 5. Start Valkey (Redis-compatible cache/queue) and wait until ready
# ---------------------------------------------------------------------------
VALKEY_ARGS=(
  --dir /var/lib/valkey
  --bind 127.0.0.1
  --port "${REDIS_PORT}"
  --protected-mode yes
  --daemonize no
)
if [[ -n "${REDIS_PASSWORD:-}" ]]; then
  VALKEY_ARGS+=(--requirepass "${REDIS_PASSWORD}")
fi

log "Starting Valkey on 127.0.0.1:${REDIS_PORT}..."
runuser -u valkey -- /usr/local/bin/valkey-server "${VALKEY_ARGS[@]}" &
VALKEY_PID=$!

for i in $(seq 1 30); do
  if ! kill -0 "$VALKEY_PID" 2>/dev/null; then
    die "Valkey exited unexpectedly during startup."
  fi
  if [[ -n "${REDIS_PASSWORD:-}" ]]; then
    if REDISCLI_AUTH="${REDIS_PASSWORD}" valkey-cli -h 127.0.0.1 -p "${REDIS_PORT}" ping 2>/dev/null | grep -q PONG; then
      break
    fi
  else
    if valkey-cli -h 127.0.0.1 -p "${REDIS_PORT}" ping 2>/dev/null | grep -q PONG; then
      break
    fi
  fi
  if (( i == 30 )); then
    die "Timed out waiting for Valkey to become ready."
  fi
  sleep 1
done
log "Valkey is ready."

# ---------------------------------------------------------------------------
# 6. Start Immich Machine Learning (unless disabled)
# ---------------------------------------------------------------------------
start_ml() {
  local active_variant=""
  if [[ "${IMMICH_AIO_TARGETARCH:-}" == "amd64" ]]; then
    active_variant="${IMMICH_AIO_ML_VARIANT_AMD64:-}"
  else
    active_variant="${IMMICH_AIO_ML_VARIANT_ARM64:-}"
  fi

  local ml_device="cpu"
  if [[ "${active_variant}" == *"openvino"* ]]; then
    ml_device="openvino"
  fi

  local ml_ld_preload=""
  # Upstream Immich disables mimalloc for OpenVINO and enables it for CPU
  if [[ "${ml_device}" == "cpu" ]]; then
    local mimalloc_path="/usr/lib/$(arch)-linux-gnu/libmimalloc.so.3"
    if [[ -f "$mimalloc_path" ]]; then
      ml_ld_preload="$mimalloc_path"
    fi
  fi

  local ml_arena="${MACHINE_LEARNING_MODEL_ARENA:-}"
  if [[ -z "$ml_arena" ]]; then
    if [[ "${ml_device}" == "cpu" ]]; then
      ml_arena="false"
    else
      ml_arena="true"
    fi
  fi

  (
    cd /usr/src
    if [[ -n "$ml_ld_preload" ]]; then
      export LD_PRELOAD="$ml_ld_preload"
    else
      unset LD_PRELOAD || true
    fi
    export DEVICE="${ml_device}"
    export PATH="/opt/venv/bin:${PATH}"
    export VIRTUAL_ENV="/opt/venv"
    export PYTHONPATH="/usr/src"
    export PYTHONDONTWRITEBYTECODE=1
    export PYTHONUNBUFFERED=1
    export IMMICH_HOST="127.0.0.1"
    export IMMICH_PORT="${IMMICH_ML_PORT}"
    export MACHINE_LEARNING_CACHE_FOLDER="${MACHINE_LEARNING_CACHE_FOLDER:-/cache}"
    export TRANSFORMERS_CACHE="${MACHINE_LEARNING_CACHE_FOLDER:-/cache}"
    export HF_HOME="${MACHINE_LEARNING_CACHE_FOLDER:-/cache}/hf-cache"
    export NEO_CACHE_DIR="${MACHINE_LEARNING_CACHE_FOLDER:-/cache}/jit/neo"
    export MACHINE_LEARNING_MODEL_ARENA="${ml_arena}"
    exec /opt/venv/bin/python3 -m immich_ml
  ) &
  ML_PID=$!
  log "Started immich-machine-learning on 127.0.0.1:${IMMICH_ML_PORT} (PID ${ML_PID}, arch=${IMMICH_AIO_TARGETARCH:-unknown}, device=${ml_device})"
}

if [[ "${IMMICH_DISABLE_ML,,}" != "true" ]]; then
  start_ml
else
  log "Bundled immich-machine-learning disabled (IMMICH_DISABLE_ML=true)."
fi

# ---------------------------------------------------------------------------
# 7. Start Immich Server
# ---------------------------------------------------------------------------
log "Starting immich-server on port ${IMMICH_PORT}..."
(
  cd /usr/src/app
  exec /usr/src/app/server/bin/start.sh
) &
SERVER_PID=$!
log "Started immich-server (PID ${SERVER_PID})."

# ---------------------------------------------------------------------------
# 8. Supervise all processes
# ---------------------------------------------------------------------------
ML_RESTART_COUNT=0
while true; do
  sleep 2

  if [[ "$SHUTTING_DOWN" == "true" ]]; then
    break
  fi

  if ! kill -0 "$PG_PID" 2>/dev/null; then
    warn "PostgreSQL (PID ${PG_PID}) exited unexpectedly!"
    shutdown_all
    exit 1
  fi

  if ! kill -0 "$VALKEY_PID" 2>/dev/null; then
    warn "Valkey (PID ${VALKEY_PID}) exited unexpectedly!"
    shutdown_all
    exit 1
  fi

  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    warn "immich-server (PID ${SERVER_PID}) exited unexpectedly!"
    shutdown_all
    exit 1
  fi

  if [[ "${IMMICH_DISABLE_ML,,}" != "true" ]] && ! kill -0 "$ML_PID" 2>/dev/null; then
    ML_RESTART_COUNT=$((ML_RESTART_COUNT + 1))
    warn "immich-machine-learning (PID ${ML_PID}) exited unexpectedly (restart #${ML_RESTART_COUNT}); restarting in 3s..."
    sleep 3
    if [[ "$SHUTTING_DOWN" != "true" ]]; then
      start_ml
    fi
  fi
done
