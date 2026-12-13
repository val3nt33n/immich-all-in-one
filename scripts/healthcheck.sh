#!/usr/bin/env bash
set -euo pipefail

# Load *_FILE secrets if configured
read_file_env() {
  local var_name="$1"
  local file_var="${var_name}_FILE"
  if [[ -n "${!file_var:-}" && -f "${!file_var}" ]]; then
    export "$var_name"="$(< "${!file_var}")"
  fi
}
read_file_env "DB_USERNAME"
read_file_env "DB_PASSWORD"
read_file_env "DB_DATABASE_NAME"
read_file_env "POSTGRES_USER"
read_file_env "POSTGRES_PASSWORD"
read_file_env "POSTGRES_DB"
read_file_env "REDIS_PASSWORD"

DB_USER="${DB_USERNAME:-${POSTGRES_USER:-postgres}}"
DB_PASS="${DB_PASSWORD:-${POSTGRES_PASSWORD:-postgres}}"
DB_NAME="${DB_DATABASE_NAME:-${POSTGRES_DB:-immich}}"
DB_PORT="${DB_PORT:-5432}"
REDIS_PORT="${REDIS_PORT:-6379}"
IMMICH_ML_PORT="${IMMICH_ML_PORT:-3003}"

# 1. PostgreSQL readiness & checksum integrity check
runuser -u postgres -- pg_isready -h 127.0.0.1 -p "${DB_PORT}" --dbname="${DB_NAME}" --username="${DB_USER}" >/dev/null || {
  echo "Healthcheck failed: PostgreSQL is not ready"
  exit 1
}

chksum_errors="$(runuser -u postgres -- env PGPASSWORD="${DB_PASS}" psql -h 127.0.0.1 -p "${DB_PORT}" --dbname="${DB_NAME}" --username="${DB_USER}" --tuples-only --no-align --command='SELECT COALESCE(SUM(checksum_failures), 0) FROM pg_stat_database')" || {
  echo "Healthcheck failed: unable to query PostgreSQL checksum status"
  exit 1
}
if [[ "${chksum_errors}" != "0" ]]; then
  echo "Healthcheck failed: PostgreSQL checksum failures detected (${chksum_errors})"
  exit 1
fi

# 2. Valkey check
if [[ -n "${REDIS_PASSWORD:-}" ]]; then
  REDISCLI_AUTH="${REDIS_PASSWORD}" valkey-cli -h 127.0.0.1 -p "${REDIS_PORT}" ping 2>/dev/null | grep -q PONG || {
    echo "Healthcheck failed: Valkey did not reply PONG"
    exit 1
  }
else
  valkey-cli -h 127.0.0.1 -p "${REDIS_PORT}" ping 2>/dev/null | grep -q PONG || {
    echo "Healthcheck failed: Valkey did not reply PONG"
    exit 1
  }
fi

# 3. Machine Learning check (unless disabled)
if [[ "${IMMICH_DISABLE_ML,,}" != "true" ]]; then
  curl -fsS -m 2 "http://127.0.0.1:${IMMICH_ML_PORT}/ping" >/dev/null || {
    echo "Healthcheck failed: immich-machine-learning did not reply to /ping"
    exit 1
  }
fi

# 4. Immich Server check
/usr/src/app/server/bin/immich-healthcheck || {
  echo "Healthcheck failed: immich-server unhealthy"
  exit 1
}
