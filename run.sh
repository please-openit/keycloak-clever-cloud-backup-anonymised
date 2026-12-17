#!/usr/bin/env bash
# =============================================================================
#  Clever Cloud task: anonymized Keycloak dump with Greenmask, uploaded to Cellar
#
#  1. greenmask dump of the linked PostgreSQL add-on (rows transformed on the fly)
#  2. upload to the linked Cellar add-on with s3cmd, then retention
#
#  Configuration: environment variables only, see README.md.
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"

log()  { printf '%s \033[1;34m[dump]\033[0m %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
warn() { printf '%s \033[1;33m[dump]\033[0m %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die()  { printf '%s \033[1;31m[dump]\033[0m %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; exit 1; }
is_true() { [[ "${1,,}" =~ ^(1|true|yes|on)$ ]]; }

# --- Settings ------------------------------------------------------------------
# Greenmask maps environment variables onto its config keys (log.level <-
# LOG_LEVEL…). A variable named after a whole section replaces that section
# and makes greenmask crash: refuse them up front.
for v in COMMON STORAGE DUMP RESTORE VALIDATE LOG CUSTOM_TRANSFORMERS; do
  [[ -z "${!v+x}" ]] || die "Environment variable $v must not be set (it overrides greenmask's '${v,,}' config section)."
done

SRC_URI="${SRC_URI:-${POSTGRESQL_ADDON_URI:-}}"
[[ -n "$SRC_URI" ]] || die "SRC_URI is missing (link a PostgreSQL add-on, or set SRC_URI)."
[[ "${GREENMASK_GLOBAL_SALT:-}" =~ ^[0-9a-fA-F]{32,}$ ]] \
  || die "GREENMASK_GLOBAL_SALT: at least 32 hexadecimal characters (openssl rand -hex 32)."
: "${CELLAR_BUCKET:?CELLAR_BUCKET is missing (name of an existing bucket in the linked Cellar add-on)}"
: "${CELLAR_ADDON_HOST:?CELLAR_ADDON_HOST is missing (link a Cellar add-on to the application)}"
: "${CELLAR_ADDON_KEY_ID:?CELLAR_ADDON_KEY_ID is missing (link a Cellar add-on to the application)}"
: "${CELLAR_ADDON_KEY_SECRET:?CELLAR_ADDON_KEY_SECRET is missing (link a Cellar add-on to the application)}"

KC_SCHEMA="${KC_SCHEMA:-public}"
[[ "$KC_SCHEMA" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "KC_SCHEMA: invalid schema name."
CELLAR_PREFIX="${CELLAR_PREFIX:-keycloak-anon}"; CELLAR_PREFIX="${CELLAR_PREFIX%/}"
UPLOAD_FORMAT="${UPLOAD_FORMAT:-tar}"
[[ "$UPLOAD_FORMAT" =~ ^(tar|dir|sql)$ ]] || die "UPLOAD_FORMAT must be 'tar', 'dir' or 'sql'."
SQL_GZIP="${SQL_GZIP:-true}"
ATTR_KEEP="${ATTR_KEEP:-locale,is_temporary_admin,terms_and_conditions}"
[[ "$ATTR_KEEP" =~ ^[A-Za-z0-9_.,-]*$ ]] || die "ATTR_KEEP: forbidden characters."
RETENTION="${RETENTION:-7}"
[[ "$RETENTION" =~ ^[0-9]+$ ]] || die "RETENTION must be a number (0 = keep everything)."
GREENMASK_JOBS="${GREENMASK_JOBS:-2}"
[[ "$GREENMASK_JOBS" =~ ^[1-9][0-9]*$ ]] || die "GREENMASK_JOBS must be a positive number."

# --- Tools ---------------------------------------------------------------------
command -v s3cmd >/dev/null || die "s3cmd not found (it is pre-installed on Clever Cloud instances, except Docker ones)."
command -v tar   >/dev/null || die "tar not found."
# greenmask comes from mise.toml: PATH first, then ask mise directly
GREENMASK_BIN="${GREENMASK_BIN:-$(command -v greenmask || (cd "$HERE" && mise which greenmask 2>/dev/null) || true)}"
[[ -x "$GREENMASK_BIN" ]] || die "greenmask not found: check mise.toml (or set GREENMASK_BIN)."
if [[ -z "${PG_BIN_PATH:-}" ]]; then
  command -v pg_dump >/dev/null || die "pg_dump not found: install the PostgreSQL client tools or set PG_BIN_PATH."
  PG_BIN_PATH="$(dirname "$(command -v pg_dump)")"
fi
[[ -x "$PG_BIN_PATH/pg_dump" ]] || die "pg_dump not found in PG_BIN_PATH=$PG_BIN_PATH."
if [[ "$UPLOAD_FORMAT" == "sql" ]]; then
  [[ -x "$PG_BIN_PATH/pg_restore" ]] || die "UPLOAD_FORMAT=sql needs pg_restore (not found in PG_BIN_PATH=$PG_BIN_PATH)."
  is_true "$SQL_GZIP" && { command -v gzip >/dev/null || die "gzip not found (or set SQL_GZIP=false)."; }
fi
PG_DUMP_MAJOR="$("$PG_BIN_PATH/pg_dump" --version | sed -E 's/.* ([0-9]+)(\.[0-9]+)*.*/\1/')"

# --- Work directory and s3cmd configuration (never in the repository) --------
WORK="$(mktemp -d "${WORK_DIR:-${TMPDIR:-/tmp}}/kc-anon.XXXXXX")"
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT
S3CFG="$WORK/s3cfg"
( umask 077; cat > "$S3CFG" <<EOF
[default]
access_key = $CELLAR_ADDON_KEY_ID
secret_key = $CELLAR_ADDON_KEY_SECRET
host_base = $CELLAR_ADDON_HOST
host_bucket = ${CELLAR_HOST_BUCKET:-%(bucket)s.$CELLAR_ADDON_HOST}
use_https = $(is_true "${CELLAR_USE_HTTPS:-true}" && echo True || echo False)
bucket_location = us-east-1
EOF
)
s3() { s3cmd --config="$S3CFG" --no-progress "$@"; }
S3_BASE="s3://$CELLAR_BUCKET/$CELLAR_PREFIX"

# --- Variables read by greenmask.yml -------------------------------------------
export GREENMASK_GLOBAL_SALT
export GM_PG_BIN_PATH="$PG_BIN_PATH" GM_TMP_DIR="$WORK" GM_DUMP_DIR="$WORK/dumps"
export GM_SRC_URI="$SRC_URI" GM_SCHEMA="$KC_SCHEMA" GM_JOBS="$GREENMASK_JOBS" GM_LOG_LEVEL="${LOG_LEVEL:-info}"
# locale,phone -> "locale", "phone"  (expr-lang list used in greenmask.yml)
export GM_ATTR_KEEP_LIST="$(printf '%s' "${ATTR_KEEP:-__none__}" | sed -E 's/[^,]+/"&"/g; s/,/, /g')"
if is_true "${KEEP_EVENTS:-false}"; then
  export GM_EXCLUDE_EVENTS="*.__kc_anon_keep_events__" GM_EXCLUDE_ADMIN_EVENTS="*.__kc_anon_keep_events__"
else
  export GM_EXCLUDE_EVENTS="*.event_entity" GM_EXCLUDE_ADMIN_EVENTS="*.admin_event_entity"
fi
mkdir -p "$GM_DUMP_DIR"

log "greenmask $("$GREENMASK_BIN" --version 2>/dev/null | awk '{print $3}'), pg_dump $PG_DUMP_MAJOR ($PG_BIN_PATH)"

# --- Pre-flight checks -------------------------------------------------------
if command -v psql >/dev/null; then
  SERVER_MAJOR="$(psql "$SRC_URI" -XtAc 'SHOW server_version_num' | cut -c1-2)"
  (( PG_DUMP_MAJOR >= SERVER_MAJOR )) \
    || die "pg_dump $PG_DUMP_MAJOR is older than the server ($SERVER_MAJOR): install a newer client or set PG_BIN_PATH."
fi
s3 ls "s3://$CELLAR_BUCKET" >/dev/null \
  || die "Bucket s3://$CELLAR_BUCKET is not reachable (it must be created beforehand: s3cmd mb s3://$CELLAR_BUCKET)."

# --- 1. Dump -------------------------------------------------------------------
log "1/2 greenmask dump (schema $KC_SCHEMA, $GREENMASK_JOBS job(s))"
"$GREENMASK_BIN" --config "$HERE/greenmask.yml" dump
DUMP_ID="$(ls -1 "$GM_DUMP_DIR" | sort | tail -1)"
DUMP_PATH="$GM_DUMP_DIR/$DUMP_ID"
[[ -n "$DUMP_ID" && -f "$DUMP_PATH/toc.dat" ]] || die "No dump produced."
log "dump $DUMP_ID: $(du -sh "$DUMP_PATH" | cut -f1)"

# --- 2. Upload to Cellar -----------------------------------------------------
NAME="keycloak-anon-$(date -u +%Y%m%dT%H%M%SZ)-$DUMP_ID"
if [[ "$UPLOAD_FORMAT" == "tar" ]]; then
  log "2/2 upload $S3_BASE/$NAME.tar"
  tar -C "$GM_DUMP_DIR" -cf "$WORK/$NAME.tar" "$DUMP_ID"
  s3 put "$WORK/$NAME.tar" "$S3_BASE/$NAME.tar" >/dev/null
  ENTRY="$NAME.tar"
elif [[ "$UPLOAD_FORMAT" == "sql" ]]; then
  # Greenmask dumps are in pg_dump directory format: pg_restore turns them
  # into a plain SQL script. The schema's own entries (CREATE SCHEMA, COMMENT ON
  # SCHEMA) are removed from the TOC so that the script loads into an empty
  # database: psql -v ON_ERROR_STOP=1 -f dump.sql
  # (pg_restore -n cannot be used: it drops Greenmask's TABLE DATA entries.)
  if is_true "$SQL_GZIP"; then ENTRY="$NAME.sql.gz"; else ENTRY="$NAME.sql"; fi
  log "2/2 upload $S3_BASE/$ENTRY"
  # Also removed: data of tables the dump does not create (tables owned by an
  # extension such as PostGIS's spatial_ref_sys: CREATE EXTENSION is not part
  # of a single-schema dump, so their COPY would fail on load).
  "$PG_BIN_PATH/pg_restore" -l "$DUMP_PATH" > "$WORK/toc.full"
  awk '
    { l = $0; gsub(/"/, "", l); n = split(l, f, " ") }
    NR == FNR { if (f[4] == "TABLE" && f[5] != "DATA") tables[f[5] "." f[6]] = 1; next }
    /^;/                                               { print; next }
    f[4] == "SCHEMA"  && f[5] == "-"                   { next }
    f[4] == "COMMENT" && f[5] == "-" && f[6] == "SCHEMA" { next }
    f[4] == "TABLE"   && f[5] == "DATA" && !((f[6] "." f[7]) in tables) {
      print "skipping data of " f[6] "." f[7] " (table not in the dump)" > "/dev/stderr"; next }
    { print }
  ' "$WORK/toc.full" "$WORK/toc.full" > "$WORK/toc.list"
  RESTORE_ARGS=(-L "$WORK/toc.list" --no-owner --no-privileges)
  if is_true "$SQL_GZIP"; then
    "$PG_BIN_PATH/pg_restore" "${RESTORE_ARGS[@]}" -f - "$DUMP_PATH" | gzip -6 > "$WORK/$ENTRY"
  else
    "$PG_BIN_PATH/pg_restore" "${RESTORE_ARGS[@]}" -f "$WORK/$ENTRY" "$DUMP_PATH"
  fi
  grep -q '^COPY ' < <(if is_true "$SQL_GZIP"; then gzip -dc "$WORK/$ENTRY"; else cat "$WORK/$ENTRY"; fi) \
    || die "The SQL script contains no data (COPY): refusing to upload it."
  rm -rf "$DUMP_PATH"   # free disk space before upload
  s3 put "$WORK/$ENTRY" "$S3_BASE/$ENTRY" >/dev/null
else
  log "2/2 upload $S3_BASE/$NAME/"
  s3 put --recursive "$DUMP_PATH/" "$S3_BASE/$NAME/" >/dev/null
  ENTRY="$NAME/"
fi

# --- Retention -----------------------------------------------------------------
if (( RETENTION > 0 )); then
  # Names start with a UTC timestamp: lexical order = chronological order
  mapfile -t ALL < <(s3 ls "$S3_BASE/" | grep -oE "$S3_BASE/keycloak-anon-[^ ]+" | sed "s#^$S3_BASE/##" | sort)
  if (( ${#ALL[@]} > RETENTION )); then
    for old in "${ALL[@]:0:${#ALL[@]}-RETENTION}"; do
      log "retention: deleting $old"
      if [[ "$old" == */ ]]; then s3 del --recursive "$S3_BASE/$old" >/dev/null; else s3 del "$S3_BASE/$old" >/dev/null; fi
    done
  fi
fi

log "done: $S3_BASE/$ENTRY"
