#!/usr/bin/env bash
# In-place PostgreSQL major upgrade script adapted from immich-app/base-images
# (postgres/major-upgrade.sh) for the single-container all-in-one deployment.
#
# Upgrades an older PostgreSQL cluster (14-18) into $PGDATA (PG 19) using
# pg_upgrade, dropping vchord/vectors beforehand (Immich v4 recreates vchord
# automatically on startup) and archiving the old cluster to *.bak for rollback.
# shellcheck disable=SC2155
set -euo pipefail

log()  { printf '[immich-aio] %s %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"; }
warn() { printf '[immich-aio] %s WARN: %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*" >&2; }
die()  {
  for line in "$@"; do
    printf '[immich-aio] %s ERROR: %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$line" >&2
  done
  exit 1
}

FOUND_CLUSTERS=()
for dir in /var/lib/postgresql{,/data}{,/[0-9][0-9]} /var/lib/postgresql/[0-9][0-9]/docker{,/[0-9][0-9]}; do
  if [[ -s "$dir/PG_VERSION" ]]; then
    FOUND_CLUSTERS+=("$dir")
  fi
done
readonly FOUND_CLUSTERS

export PGUSER="${POSTGRES_USER:-postgres}"
export PGDATABASE="${POSTGRES_DB:-$PGUSER}"
export PGPASSWORD="${POSTGRES_PASSWORD:-}"
readonly PGUSER PGDATABASE PGPASSWORD

readonly NEW_CLUSTER="$(realpath -m "$PGDATA")"
readonly NEW_MAJOR="${PG_MAJOR:?}"
readonly OLD_CLUSTER="$(realpath -m "${PGDATAOLD:-${FOUND_CLUSTERS[0]:-/nonexistent}}")"
OLD_MAJOR=""
if [[ -s "$OLD_CLUSTER/PG_VERSION" ]]; then
  OLD_MAJOR="$(tr -d '[:space:]' < "$OLD_CLUSTER/PG_VERSION")"
fi
readonly OLD_MAJOR
readonly STAGED_CLUSTER="${NEW_CLUSTER}.tmp"

if [[ "$NEW_CLUSTER" == "$OLD_CLUSTER"/* ]]; then
  readonly OLD_CLUSTER_BACKUP="${OLD_CLUSTER}/${OLD_MAJOR}.bak"
else
  readonly OLD_CLUSTER_BACKUP="${OLD_CLUSTER}.bak"
fi

readonly OLD_BIN="/usr/lib/postgresql/${OLD_MAJOR}/bin"
readonly NEW_BIN="/usr/lib/postgresql/${NEW_MAJOR}/bin"
readonly WORK="/tmp/major-upgrade"
readonly CONFIG_FILES=(postgresql.conf postgresql.auto.conf postgresql.override.conf pg_hba.conf pg_ident.conf)
readonly ROOT_CLUSTER_ENTRIES=(base global pg_commit_ts pg_dynshmem pg_logical pg_multixact
  pg_notify pg_replslot pg_serial pg_snapshots pg_stat pg_stat_tmp
  pg_subtrans pg_tblspc pg_twophase pg_wal pg_xact "${CONFIG_FILES[@]}"
  postmaster.opts postmaster.pid current_logfiles log pg_log
  backup_label.old tablespace_map.old
  pg_vectors pgsql_tmp_vchord_sampling)

OLD_ENCODING="UTF8"
OLD_COLLATE="en_US.UTF-8"
OLD_CTYPE="en_US.UTF-8"
UPGRADE_USER="$PGUSER"

new_cluster_is_inside_old() { [[ "$NEW_CLUSTER" == "$OLD_CLUSTER"/* ]]; }
mount_of() { findmnt -no TARGET -T "$1"; }

init_staged_cluster() {
  log "Initializing staged PostgreSQL ${NEW_MAJOR} cluster (encoding=${OLD_ENCODING}, collate=${OLD_COLLATE}, ctype=${OLD_CTYPE})..."
  local control checksums=--data-checksums
  control="$(LC_ALL=C "$OLD_BIN/pg_controldata" "$OLD_CLUSTER")"
  if grep -q '^Data page checksum version: *0$' <<< "$control"; then
    checksums=--no-data-checksums
  fi
  "$NEW_BIN/initdb" --no-sync \
    -D "$STAGED_CLUSTER" \
    -U "$UPGRADE_USER" \
    --encoding="$OLD_ENCODING" \
    --lc-collate="$OLD_COLLATE" \
    --lc-ctype="$OLD_CTYPE" \
    -A trust \
    "$checksums" >/dev/null
}

prepare_old_cluster() {
  log "Starting old PostgreSQL ${OLD_MAJOR} cluster to inspect locale and drop vector extensions..."
  local database databases
  "$OLD_BIN/pg_ctl" -D "$OLD_CLUSTER" -w -l "$WORK/old.log" \
    -o "-k $WORK -c listen_addresses= -c shared_preload_libraries=vchord.so" start >/dev/null || {
      cat "$WORK/old.log" >&2
      die "The old PostgreSQL ${OLD_MAJOR} cluster failed to start"
    }
  trap '"$OLD_BIN/pg_ctl" -D "$OLD_CLUSTER" -m fast -w stop >/dev/null 2>&1 || true; trap - EXIT RETURN' EXIT RETURN

  # Detect the cluster's bootstrap superuser (falls back to PGUSER)
  local detected_super
  detected_super="$("$NEW_BIN/psql" -X -At -h "$WORK" -U "$PGUSER" -d postgres \
    -c "SELECT rolname FROM pg_roles WHERE rolsuper ORDER BY oid LIMIT 1" 2>/dev/null || true)"
  if [[ -n "$detected_super" ]]; then
    UPGRADE_USER="$detected_super"
  fi

  # Capture exact locale & encoding from pg_database (works across PostgreSQL 14-19)
  OLD_ENCODING="$("$NEW_BIN/psql" -X -At -h "$WORK" -U "$UPGRADE_USER" -d postgres \
    -c "SELECT pg_encoding_to_char(encoding) FROM pg_database WHERE datname = 'template1'")"
  OLD_COLLATE="$("$NEW_BIN/psql" -X -At -h "$WORK" -U "$UPGRADE_USER" -d postgres \
    -c "SELECT datcollate FROM pg_database WHERE datname = 'template1'")"
  OLD_CTYPE="$("$NEW_BIN/psql" -X -At -h "$WORK" -U "$UPGRADE_USER" -d postgres \
    -c "SELECT datctype FROM pg_database WHERE datname = 'template1'")"

  log "Dropping vchord and pgvecto.rs extensions from old PostgreSQL ${OLD_MAJOR} databases..."
  databases="$("$NEW_BIN/psql" -X -At -h "$WORK" -U "$UPGRADE_USER" -d postgres \
    -c "SELECT datname FROM pg_database WHERE datallowconn")" ||
    die "Could not connect to the old cluster as ${UPGRADE_USER}"

  while IFS= read -r database; do
    [[ -z "$database" ]] && continue
    "$NEW_BIN/psql" -X -q -h "$WORK" -U "$UPGRADE_USER" -d "$database" -v ON_ERROR_STOP=1 \
      -c "DROP EXTENSION IF EXISTS vectors" \
      -c "DROP EXTENSION IF EXISTS vchord CASCADE" ||
      die "Could not drop vchord or pgvecto.rs from '${database}' in the old cluster." \
        "If pgvecto.rs is still in use, start the previous image and run 'DROP EXTENSION IF EXISTS vectors CASCADE;' on '${database}' first."
  done <<< "$databases"
}

transfer_with_pg_upgrade() {
  local mode=--copy-file-range
  log "Running pg_upgrade (${OLD_MAJOR} -> ${NEW_MAJOR})..."
  while true; do
    if (cd "$WORK" && LC_MESSAGES=C "$NEW_BIN/pg_upgrade" "$mode" \
      --username="$UPGRADE_USER" \
      --old-bindir="$OLD_BIN" --new-bindir="$NEW_BIN" \
      --old-datadir="$OLD_CLUSTER" --new-datadir="$STAGED_CLUSTER" \
      --old-options "-c shared_preload_libraries=vchord.so" \
      --socketdir="$WORK" >"$WORK/pg_upgrade.log" 2>&1); then
      return
    fi
    if [[ "$mode" == --copy-file-range ]] && grep -q 'could not copy file range' "$WORK/pg_upgrade.log"; then
      warn "copy_file_range is not supported on this filesystem; retrying pg_upgrade with --copy"
      rm -rf "$STAGED_CLUSTER"
      init_staged_cluster
      mode=--copy
      continue
    fi
    cat "$WORK/pg_upgrade.log" >&2
    find "$STAGED_CLUSTER/pg_upgrade_output.d" -type f \( -name '*.log' -o -name '*.txt' \) -exec tail -n 25 -v {} + >&2 || true
    rm -rf "$STAGED_CLUSTER"
    die "pg_upgrade failed; see logs above. Your original PostgreSQL ${OLD_MAJOR} data in ${OLD_CLUSTER} was NOT deleted."
  done
}

copy_config_files() {
  local file
  for file in "${CONFIG_FILES[@]}"; do
    if [[ -f "$OLD_CLUSTER/$file" ]]; then
      cp "$OLD_CLUSTER/$file" "$STAGED_CLUSTER/"
    fi
  done
  sed -i '/^\s*shared_preload_libraries.*vectors/d' "$STAGED_CLUSTER"/postgresql*.conf
}

archive_old_cluster() {
  local entry restore="rename ${OLD_CLUSTER_BACKUP} back to ${OLD_CLUSTER}"
  if new_cluster_is_inside_old; then
    restore="move the contents of ${OLD_CLUSTER_BACKUP} back into ${OLD_CLUSTER}"
    for entry in "${ROOT_CLUSTER_ENTRIES[@]}" PG_VERSION; do
      if [[ -e "$OLD_CLUSTER/$entry" || -L "$OLD_CLUSTER/$entry" ]]; then
        mv -T "$OLD_CLUSTER/$entry" "$OLD_CLUSTER_BACKUP/$entry"
      fi
    done
  else
    mv -T "$OLD_CLUSTER" "$OLD_CLUSTER_BACKUP"
  fi
  log "Archived old PostgreSQL ${OLD_MAJOR} cluster to ${OLD_CLUSTER_BACKUP}."
  log "Once Immich v4 is verified healthy, you may delete ${OLD_CLUSTER_BACKUP}. To roll back, remove ${NEW_CLUSTER}, ${restore}, and switch back to the previous image."
}

main() {
  local new_major=""
  if [[ -s "$NEW_CLUSTER/PG_VERSION" ]]; then
    new_major="$(tr -d '[:space:]' < "$NEW_CLUSTER/PG_VERSION")"
  fi
  if [[ "$new_major" == "$NEW_MAJOR" ]]; then
    if [[ -n "$OLD_MAJOR" && "$OLD_MAJOR" != "$NEW_MAJOR" && -d "$OLD_CLUSTER_BACKUP" && ! -e "$OLD_CLUSTER_BACKUP/PG_VERSION" ]]; then
      log "Completing archive of old PostgreSQL ${OLD_MAJOR} cluster..."
      archive_old_cluster
    fi
    return
  fi

  [[ -z "$(ls -A "$NEW_CLUSTER" 2>/dev/null)" ]] ||
    die "PGDATA (${NEW_CLUSTER}) is not empty (found ${new_major:+PostgreSQL }${new_major:-other files})."

  [[ -z "${PGDATAOLD:-}" || -n "$OLD_MAJOR" ]] ||
    die "There is no PostgreSQL cluster in PGDATAOLD (${PGDATAOLD})."

  if [[ -z "$OLD_MAJOR" || "$OLD_MAJOR" == "$NEW_MAJOR" ]]; then
    return
  fi

  [[ -n "${PGDATAOLD:-}" || "${#FOUND_CLUSTERS[@]}" == 1 ]] ||
    die "Found multiple PostgreSQL clusters: ${FOUND_CLUSTERS[*]}. Set PGDATAOLD to the one to upgrade."

  [[ -x "$OLD_BIN/postgres" ]] ||
    die "This upgrade image cannot upgrade PostgreSQL ${OLD_MAJOR} (missing ${OLD_BIN}/postgres)."

  mkdir -p "$(dirname "$NEW_CLUSTER")"
  [[ "$(mount_of "$OLD_CLUSTER")" == "$(mount_of "$(dirname "$NEW_CLUSTER")")" ]] ||
    die "Old cluster (${OLD_CLUSTER}) and new cluster (${NEW_CLUSTER}) must be on the same volume."

  if [[ "$(id -u)" == 0 ]]; then
    chown postgres:postgres "$(dirname "$NEW_CLUSTER")" "$(dirname "$OLD_CLUSTER_BACKUP")"
    exec runuser -u postgres -- env \
      PGDATA="$PGDATA" \
      PGDATAOLD="${PGDATAOLD:-}" \
      PG_MAJOR="$PG_MAJOR" \
      POSTGRES_USER="$PGUSER" \
      POSTGRES_DB="$PGDATABASE" \
      POSTGRES_PASSWORD="$PGPASSWORD" \
      PATH="$PATH" \
      "$0"
  fi

  [[ -z "$(ls -A "$OLD_CLUSTER_BACKUP" 2>/dev/null)" ]] ||
    die "${OLD_CLUSTER_BACKUP} already holds a backup from an earlier upgrade; move or delete it, then restart."

  [[ -d "$OLD_CLUSTER_BACKUP" ]] || mkdir -m 700 "$OLD_CLUSTER_BACKUP"

  log "Upgrading PostgreSQL ${OLD_MAJOR} (${OLD_CLUSTER}) -> PostgreSQL ${NEW_MAJOR} (${NEW_CLUSTER})..."
  rm -rf "$STAGED_CLUSTER" "$WORK"
  rm -f "$OLD_CLUSTER/postmaster.pid"
  mkdir -p "$WORK"

  prepare_old_cluster
  init_staged_cluster
  transfer_with_pg_upgrade
  copy_config_files

  log "Committing upgraded PostgreSQL ${NEW_MAJOR} cluster to ${NEW_CLUSTER}..."
  mv -T "$STAGED_CLUSTER" "$NEW_CLUSTER"
  archive_old_cluster
  rm -rf "$WORK"

  log "Major upgrade ${OLD_MAJOR} -> ${NEW_MAJOR} complete!"
}

main
warn "This -upgrade image is only intended for migrating PostgreSQL. Once Immich v4 is verified healthy, switch to the standard tag without -upgrade (e.g. :latest)."
