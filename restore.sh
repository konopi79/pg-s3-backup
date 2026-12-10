#!/usr/bin/env bash
#
# The other half of a backup: getting the data back. Run this from a machine that
# holds the age *private* key -- the backup service deliberately has only the public
# one, so it can write backups it cannot read.
#
#   docker run --rm -it --entrypoint restore.sh \
#     -e BACKUP_BUCKET -e BACKUP_ENDPOINT -e BACKUP_ACCESS_KEY_ID -e BACKUP_SECRET_ACCESS_KEY \
#     -v ~/.keys/project.age:/key:ro -e AGE_KEY_FILE=/key \
#     pg-s3-backup list
#
# See README.md for the full disaster-recovery runbook.
set -euo pipefail
# shellcheck source=common.sh
. /usr/local/bin/common.sh

usage() {
  cat <<'TXT'
restore.sh <command>

  list [daily|monthly]            what the off-site bucket holds
  into <key|latest> <target-url>  restore a dump into a database
  verify [key|latest]             restore into VERIFY_DATABASE_URL and count rows
  files                           copy the files back into the application's bucket

Needs the BACKUP_* credentials; everything that decrypts also needs AGE_KEY_FILE.
TXT
  exit "${1:-1}"
}

resolve_key() {
  local key="$1" line filter=()
  if [[ "$key" == "latest" ]]; then
    # Sorting by object key would order by the project name first and the timestamp
    # only second, so "latest" would quietly mean "alphabetically last project" in a
    # bucket holding more than one. Sort on the modification time instead, and narrow
    # to this project's dumps when a name is given.
    if [[ -n "${BACKUP_NAME:-}" ]]; then filter=(--include "*/$BACKUP_NAME-*"); fi
    # Objects below the floor are failed runs -- an age header over an empty dump
    # is about 200 bytes -- and they stay in the bucket, because nothing in the
    # backup path is allowed to delete. Skipping them here is what stops "latest"
    # from handing back this morning's failure at the worst possible moment.
    line="$(rclone lsf --files-only --recursive --format tsp --separator '|' \
      "${filter[@]}" "dest:$BACKUP_BUCKET/db/" |
      awk -F'|' -v floor="$MIN_DUMP_BYTES" '$2 >= floor' | sort | tail -1)"
    [[ -n "$line" ]] || die "no usable dump under db/${BACKUP_NAME:+ for $BACKUP_NAME}"
    key="db/${line##*|}"
    log "latest dump is $key"
  fi
  printf '%s' "$key"
}

# Streams a dump out of the bucket and decrypts it on the way past.
stream_dump() {
  require AGE_KEY_FILE
  [[ -r "$AGE_KEY_FILE" ]] || die "cannot read the private key at $AGE_KEY_FILE"
  rclone cat "dest:$BACKUP_BUCKET/$1" | age --decrypt --identity "$AGE_KEY_FILE"
}

cmd_list() {
  configure_dest
  rclone lsl "dest:$BACKUP_BUCKET/db/${1:-}"
}

cmd_into() {
  local key="$1" target="${2:-}" size
  [[ -n "$target" ]] || usage
  configure_dest
  key="$(resolve_key "$key")"

  # Also checked for an explicitly named key, so that reaching for one by hand in
  # a hurry cannot restore a failed run over a live database.
  size="$(rclone size --json "dest:$BACKUP_BUCKET/$key" | jq -r '.bytes')"
  ((size >= MIN_DUMP_BYTES)) ||
    die "$key is only ${size} B -- that is a failed run, not a dump"

  log "restoring $key into $(redact "$target")"
  # --clean --if-exists so a half-finished attempt can simply be repeated; without
  # it the second run drowns in "already exists" and hides the real errors.
  if [[ "${SKIP_EXTENSIONS:-false}" == "true" ]]; then
    # A managed Postgres often has extensions a plain one does not (rock8 ships
    # pg_stat_kcache), and CREATE EXTENSION then stops the restore dead. That is
    # right for a real restore -- you want to know -- but it would make the drill
    # impossible to run anywhere except on an identical server, and a drill nobody
    # can run is a drill nobody does. Filtering needs the archive's table of
    # contents, which needs a seekable file, so the dump is materialised here
    # rather than streamed.
    TMPDIR_RESTORE="$(mktemp -d)"
    trap 'rm -rf "$TMPDIR_RESTORE"' EXIT
    stream_dump "$key" >"$TMPDIR_RESTORE/dump"
    # A foreign server, its user mappings and its foreign tables stand on a wrapper
    # that is itself an extension -- rock8 has `file_fdw` serving `pglog` and the
    # `public.postgres_log_*` tables over it -- so they go with the extensions.
    pg_restore --list "$TMPDIR_RESTORE/dump" |
      grep -v 'EXTENSION' |
      grep -Ev '^[0-9]+; [0-9]+ [0-9]+ (SERVER|USER MAPPING|FOREIGN TABLE) ' >"$TMPDIR_RESTORE/toc"
    # Skipping an extension is not enough on its own: a managed Postgres also brings
    # schemas of its own whose objects are built on those extensions -- rock8 dumps
    # carry `metric_helpers` (a function returning SETOF public.pg_stat_statements),
    # `user_management`, `zmon_utils` (PL/Python) and `cron` (pg_cron's schema, which
    # the skipped extension would have created) -- and the first of them stops the
    # drill with "type ... does not exist". They belong to the platform, not to the
    # application, so the drill leaves them out too. Space-separated; set
    # SKIP_SCHEMAS= to keep them.
    #
    # VERIFY_SCHEMAS turns that round: restore only the named schemas. For an
    # application that keeps its tables out of `public` it is the sturdier choice,
    # since whatever the platform adds next lands outside the restore instead of
    # stopping it. pg_restore --schema leaves out the CREATE SCHEMA itself, hence the
    # explicit one.
    local -a schema_args=()
    local schema
    if [[ -n "${VERIFY_SCHEMAS:-}" ]]; then
      for schema in $VERIFY_SCHEMAS; do
        psql "$target" --quiet --command "CREATE SCHEMA IF NOT EXISTS \"$schema\";"
        schema_args+=(--schema="$schema")
      done
    else
      for schema in ${SKIP_SCHEMAS-metric_helpers user_management zmon_utils cron}; do
        schema_args+=(--exclude-schema="$schema")
      done
    fi
    pg_restore --dbname="$target" --no-owner --no-privileges --clean --if-exists \
      --exit-on-error --use-list="$TMPDIR_RESTORE/toc" "${schema_args[@]}" \
      "$TMPDIR_RESTORE/dump"
    if [[ -n "${VERIFY_SCHEMAS:-}" ]]; then
      log "restore ok (only $VERIFY_SCHEMAS, extensions skipped)"
    else
      log "restore ok (extensions and platform schemas skipped)"
    fi
  else
    stream_dump "$key" |
      pg_restore --dbname="$target" --no-owner --no-privileges --clean --if-exists --exit-on-error
    log "restore ok"
  fi
}

cmd_verify() {
  local key="${1:-latest}" target="${VERIFY_DATABASE_URL:-}"
  [[ -n "$target" ]] || die "set VERIFY_DATABASE_URL to a scratch database (it gets wiped)"
  # The drill runs against whatever scratch server is to hand, so it does not insist
  # on the source's extensions. A real `into` still does. Set it explicitly to override.
  export SKIP_EXTENSIONS="${SKIP_EXTENSIONS:-true}"
  cmd_into "$key" "$target"

  # A restore that reports success but produces an empty schema is worth nothing,
  # so the drill ends by looking at what actually landed.
  log "row counts in the restored database:"
  psql "$target" --tuples-only --no-align --command "
    SELECT relname || ': ' || n_live_tup
    FROM pg_stat_user_tables
    WHERE n_live_tup > 0
    ORDER BY n_live_tup DESC
    LIMIT 20;"
}

cmd_files() {
  configure_dest
  configure_src
  log "copying files back into $SRC_BUCKET"
  # copy, not sync -- restoring must not delete anything that is already there.
  rclone copy --size-only --transfers 4 "dest:$BACKUP_BUCKET/files/" "src:$SRC_BUCKET"
  log "files ok"
}

case "${1:-}" in
  list) shift; cmd_list "$@" ;;
  into) shift; [[ $# -ge 2 ]] || usage; cmd_into "$@" ;;
  verify) shift; cmd_verify "$@" ;;
  files) shift; cmd_files "$@" ;;
  -h | --help | help) usage 0 ;;
  *) usage ;;
esac
