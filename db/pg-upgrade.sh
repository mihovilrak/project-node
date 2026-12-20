#!/bin/bash
# Moves db_data to a new PostgreSQL major on `docker compose up`, in two
# one-shot services that exit straight away when there is nothing to do:
#   dump     runs in the previous major's image: dumps that major's cluster to
#            $PGROOT/upgrade/pg<old>.dump unless a newer cluster exists.
#   restore  runs in db's image: restores the newest older dump into a new
#            cluster unless db's major already has one.
# The old cluster is left untouched, so rolling back only needs the previous
# release.

set -eo pipefail

PGROOT=/var/lib/postgresql
DUMP_DIR=$PGROOT/upgrade

has_cluster() { [ -s "$PGROOT/$1/docker/PG_VERSION" ]; }

newest_major() {
  for f in "$PGROOT"/*/docker/PG_VERSION; do
    [ -s "$f" ] && cat "$f"
  done | sort -n | tail -n 1
}

dump() {
  local data=$PGROOT/$PG_MAJOR/docker
  has_cluster "$PG_MAJOR" || exit 0
  [ "$(newest_major)" -gt "$PG_MAJOR" ] && exit 0

  # A second postmaster on the same files would corrupt them, and the lock file
  # doesn't protect across containers.
  if [ -e "$data/postmaster.pid" ] && pg_isready -q -h db -t 3; then
    echo "PostgreSQL $PG_MAJOR is still running in db. Run 'docker compose stop db', then 'docker compose up -d' again." >&2
    exit 1
  fi

  echo "Dumping PostgreSQL $PG_MAJOR for the upgrade"
  mkdir -p "$DUMP_DIR"
  local out=$DUMP_DIR/pg$PG_MAJOR.dump
  pg_ctl -D "$data" -o "-c listen_addresses=''" -w start
  trap "pg_ctl -D '$data' -m fast -w stop" EXIT
  PGPASSWORD=$(cat "$POSTGRES_PASSWORD_FILE") \
    pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc -f "$out.partial"
  mv "$out.partial" "$out"
  echo "Dumped to $out"
}

restore() {
  has_cluster "$PG_MAJOR" && exit 0

  local f n old=0
  for f in "$DUMP_DIR"/pg*.dump; do
    n=${f##*/pg}
    n=${n%.dump}
    case "$n" in ''|*[!0-9]*) continue ;; esac
    if [ "$n" -lt "$PG_MAJOR" ] && [ "$n" -gt "$old" ]; then old=$n; fi
  done
  [ "$old" -gt 0 ] || exit 0
  local dump=$DUMP_DIR/pg$old.dump

  echo "Restoring $dump into PostgreSQL $PG_MAJOR"
  # Off the default PGDATA, so the entrypoint skips its old-data check.
  export PGDATA=$PGROOT/$PG_MAJOR/upgrade
  rm -rf "$PGDATA"

  source /usr/local/bin/docker-entrypoint.sh
  docker_setup_env
  docker_create_db_directories
  docker_verify_minimum_env
  docker_init_database_dir
  pg_setup_hba_conf postgres
  export PGPASSWORD=$POSTGRES_PASSWORD
  docker_temp_server_start postgres
  docker_setup_db
  # Grants are skipped; migrate re-creates the app role and re-applies them.
  pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
    --no-owner --no-privileges --single-transaction --exit-on-error "$dump"
  docker_temp_server_stop

  local dest=$PGROOT/$PG_MAJOR/docker
  # A start of db's image before the restore leaves an empty dir behind.
  rmdir "$dest" 2> /dev/null || [ ! -e "$dest" ] \
    || mv "$dest" "$dest.replaced-$(date +%Y%m%d%H%M%S)"
  mv "$PGDATA" "$dest"
  # Renamed so a later run never restores it again.
  mv "$dump" "$DUMP_DIR/pg$old-to-pg$PG_MAJOR.dump"
  echo "Upgraded to PostgreSQL $PG_MAJOR; the $old cluster is kept in $PGROOT/$old"
}

case "${1:-}" in
  dump) dump ;;
  restore) restore ;;
  *) echo "Usage: $0 dump|restore" >&2; exit 2 ;;
esac
