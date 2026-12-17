#!/usr/bin/env bash
# =============================================================================
#  Clever Cloud task: anonymized Keycloak dump with Greenmask, uploaded to Cellar
#
#  1. greenmask dump of the linked PostgreSQL add-on (rows transformed on the fly)
#  2. upload to the linked Cellar add-on with s3cmd
#
#  Configuration: environment variables only, see README.md.
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

log() { echo "$(date -u +%H:%M:%S) [dump] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

# --- Settings ------------------------------------------------------------------
SRC_URI="${SRC_URI:-${POSTGRESQL_ADDON_URI:-}}"
KC_SCHEMA="${KC_SCHEMA:-public}"
UPLOAD_FORMAT="${UPLOAD_FORMAT:-tar}"
CELLAR_PREFIX="${CELLAR_PREFIX:-keycloak-anon}"

[[ -n "$SRC_URI" ]] || die "SRC_URI is missing (link a PostgreSQL add-on, or set SRC_URI)."
[[ "${GREENMASK_GLOBAL_SALT:-}" =~ ^[0-9a-fA-F]{32,}$ ]] || die "GREENMASK_GLOBAL_SALT: at least 32 hex characters (openssl rand -hex 32)."
[[ "$UPLOAD_FORMAT" =~ ^(tar|sql)$ ]] || die "UPLOAD_FORMAT must be 'tar' or 'sql'."
for v in CELLAR_BUCKET CELLAR_ADDON_HOST CELLAR_ADDON_KEY_ID CELLAR_ADDON_KEY_SECRET; do
  [[ -n "${!v:-}" ]] || die "$v is missing (link a Cellar add-on, and set CELLAR_BUCKET)."
done
# Greenmask maps environment variables onto its config: a variable named after
# a whole section (DUMP, LOG…) replaces that section and makes greenmask crash.
for v in COMMON STORAGE DUMP RESTORE VALIDATE LOG CUSTOM_TRANSFORMERS; do
  [[ -z "${!v+x}" ]] || die "Environment variable $v must not be set (it overrides greenmask's config)."
done

GREENMASK="$(command -v greenmask || mise which greenmask)"   # installed by mise.toml
PG_BIN_PATH="${PG_BIN_PATH:-$(dirname "$(command -v pg_dump || echo /pg_dump-not-found)")}"
[[ -x "$PG_BIN_PATH/pg_dump" ]] || die "pg_dump not found: install the PostgreSQL client tools or set PG_BIN_PATH."

# --- Work directory and s3cmd configuration ----------------------------------
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
( umask 077; cat > "$WORK/s3cfg" <<EOF
[default]
access_key = $CELLAR_ADDON_KEY_ID
secret_key = $CELLAR_ADDON_KEY_SECRET
host_base = $CELLAR_ADDON_HOST
host_bucket = %(bucket)s.$CELLAR_ADDON_HOST
use_https = True
EOF
)
s3() { s3cmd --config="$WORK/s3cfg" --no-progress "$@"; }
S3_BASE="s3://$CELLAR_BUCKET/${CELLAR_PREFIX%/}"

# --- 1. Dump (variables read by greenmask.yml) ---------------------------------
export GREENMASK_GLOBAL_SALT GM_SRC_URI="$SRC_URI" GM_SCHEMA="$KC_SCHEMA" \
       GM_PG_BIN_PATH="$PG_BIN_PATH" GM_TMP_DIR="$WORK" GM_DUMP_DIR="$WORK/dumps"
mkdir -p "$GM_DUMP_DIR"
log "1/2 greenmask dump (schema $KC_SCHEMA)"
"$GREENMASK" --config greenmask.yml dump
DUMP_ID="$(ls "$GM_DUMP_DIR")"
[[ -f "$GM_DUMP_DIR/$DUMP_ID/toc.dat" ]] || die "No dump produced."

# --- 2. Upload -----------------------------------------------------------------
NAME="keycloak-anon-$(date -u +%Y%m%dT%H%M%SZ)-$DUMP_ID"
if [[ "$UPLOAD_FORMAT" == "tar" ]]; then
  FILE="$NAME.tar"
  tar -C "$GM_DUMP_DIR" -cf "$WORK/$FILE" "$DUMP_ID"
else
  # Plain SQL script, loadable into an empty database with psql. Removed from
  # the TOC: the schema itself (CREATE SCHEMA, COMMENT ON SCHEMA), and data of
  # tables the dump does not create (tables owned by an extension, e.g.
  # PostGIS's spatial_ref_sys). pg_restore -n cannot be used: it drops
  # Greenmask's data entries.
  FILE="$NAME.sql.gz"
  "$PG_BIN_PATH/pg_restore" -l "$GM_DUMP_DIR/$DUMP_ID" | tr -d '"' > "$WORK/toc"
  awk 'NR == FNR { if ($4 == "TABLE" && $5 != "DATA") t[$5 "." $6]; next }
       $4 == "SCHEMA" || ($4 == "COMMENT" && $6 == "SCHEMA") { next }
       $4 == "TABLE" && $5 == "DATA" && !(($6 "." $7) in t)  { next }
       { print }' "$WORK/toc" "$WORK/toc" > "$WORK/toc.list"
  "$PG_BIN_PATH/pg_restore" -L "$WORK/toc.list" --no-owner --no-privileges -f - "$GM_DUMP_DIR/$DUMP_ID" \
    | gzip > "$WORK/$FILE"
fi
log "2/2 upload $S3_BASE/$FILE ($(du -h "$WORK/$FILE" | cut -f1))"
s3 put "$WORK/$FILE" "$S3_BASE/$FILE" >/dev/null

log "done: $S3_BASE/$FILE"
