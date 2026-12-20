#!/usr/bin/env bash
# Back up the shared MySQL databases and Elasticsearch indices of this server.
#
# Usage:
#   ./scripts/backup.sh [--dir DIR] [--keep-daily N] [--keep-weekly N] [--skip-es]
#
# Each run writes one folder per day, <backup dir>/YYYY-MM-DD/, holding
#   mysql.sql.gz   every application database (not the mysql/sys system schemas)
#   env.backup     a copy of this checkout's .env (mode 600)
#   SHA256SUMS     checksums of the files above
# and takes the Elasticsearch snapshot daily_YYYY-MM-DD into ./es_bk. Snapshots
# are incremental, so the repository grows by the changed segments only.
#
# Retention: the newest --keep-daily days are kept, plus the newest
# --keep-weekly Sundays. Older folders and their snapshots are removed.
#
# Settings (flags win over the environment, which wins over .env):
#   BACKUP_DIR           default ./backups
#   BACKUP_KEEP_DAILY    default 7
#   BACKUP_KEEP_WEEKLY   default 4
#   BACKUP_RSYNC_TARGET  optional user@host:/path; the backup folder and es_bk
#                        are copied there with rsync after a successful run
#
# Exit status is non-zero on any failure, so cron mails the output (set MAILTO)
# and a monitor can watch the exit code. Run ./scripts/backup-verify.sh to prove
# a backup can be restored.

set -euo pipefail

cd "$(dirname "$0")/.."
INFRA_DIR=$PWD

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

[[ -f .env ]] || die ".env not found. Run ./init.sh first."

read_env_value() {
  local file="$1" key="$2" value
  value=$(grep -E "^${key}=" "$file" | tail -n1 | cut -d= -f2- | tr -d '\r' || true)
  value=${value#\"}; value=${value%\"}
  value=${value#\'}; value=${value%\'}
  printf '%s\n' "$value"
}
setting() { # name default
  local v="${!1:-}"
  [[ -n "$v" ]] || v=$(read_env_value .env "$1")
  printf '%s\n' "${v:-$2}"
}

BACKUP_DIR=$(setting BACKUP_DIR "$INFRA_DIR/backups")
KEEP_DAILY=$(setting BACKUP_KEEP_DAILY 7)
KEEP_WEEKLY=$(setting BACKUP_KEEP_WEEKLY 4)
RSYNC_TARGET=$(setting BACKUP_RSYNC_TARGET "")
ES_PORT=$(setting ELASTICSEARCH_HOST_PORT 9202)
SKIP_ES=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir) BACKUP_DIR="${2:?--dir needs a value}"; shift 2 ;;
    --keep-daily) KEEP_DAILY="${2:?--keep-daily needs a value}"; shift 2 ;;
    --keep-weekly) KEEP_WEEKLY="${2:?--keep-weekly needs a value}"; shift 2 ;;
    --skip-es) SKIP_ES=1; shift ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
[[ "$KEEP_DAILY" =~ ^[1-9][0-9]*$ ]] || die "--keep-daily must be a positive number"
[[ "$KEEP_WEEKLY" =~ ^[0-9]+$ ]] || die "--keep-weekly must be a number"

ES_URL="http://127.0.0.1:${ES_PORT}"
TODAY=$(date +%F)
umask 077
mkdir -p "$BACKUP_DIR"
BACKUP_DIR=$(cd "$BACKUP_DIR" && pwd)

# One run at a time: a slow dump must not overlap the next cron start.
LOCK="$BACKUP_DIR/.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  other=$(cat "$LOCK/pid" 2>/dev/null || true)
  if [[ -n "$other" ]] && kill -0 "$other" 2>/dev/null; then
    die "another backup is running (pid $other)"
  fi
  log "removing a stale lock from pid ${other:-unknown}"
  rm -rf "$LOCK"; mkdir "$LOCK"
fi
echo $$ > "$LOCK/pid"
WORK=""
cleanup() {
  local rc=$?
  rm -rf "$LOCK"
  [[ -n "$WORK" ]] && rm -rf "$WORK"
  if [[ $rc -ne 0 ]]; then log "BACKUP FAILED (exit $rc)" >&2; fi
}
trap cleanup EXIT

# --- MySQL -------------------------------------------------------------------
WORK="$BACKUP_DIR/.${TODAY}.partial"
rm -rf "$WORK"; mkdir "$WORK"

log "MySQL: dumping the application databases"
docker compose exec -T mysql sh -c '
  set -e
  dbs=$(mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -N -B 2>/dev/null \
        -e "SELECT schema_name FROM information_schema.schemata WHERE schema_name NOT IN (\"mysql\",\"sys\",\"information_schema\",\"performance_schema\")" | tr "\n" " ")
  [ -n "$dbs" ] || { echo "no application databases found" >&2; exit 3; }
  exec mysqldump -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction --routines --events --databases $dbs 2>/dev/null
' | gzip > "$WORK/mysql.sql.gz"

# A dump that stops half way still gzips cleanly, so check its last line too.
gzip -t "$WORK/mysql.sql.gz" || die "the MySQL dump is not valid gzip"
gzip -dc "$WORK/mysql.sql.gz" | tail -n 3 | grep -q 'Dump completed' \
  || die "the MySQL dump is incomplete (no 'Dump completed' trailer)"
DBS=$(gzip -dc "$WORK/mysql.sql.gz" | grep -E '^CREATE DATABASE' | sed -E 's/.*`([^`]+)`.*/\1/' | tr '\n' ' ')
log "MySQL: ok, $(du -h "$WORK/mysql.sql.gz" | cut -f1), databases: ${DBS:-none}"

cp .env "$WORK/env.backup"
chmod 600 "$WORK/env.backup"

# --- Elasticsearch -----------------------------------------------------------
SNAP="daily_${TODAY}"
if [[ $SKIP_ES -eq 0 ]]; then
  es() { curl -fsS "$@"; }
  es "$ES_URL/_cluster/health?wait_for_status=yellow&timeout=30s" >/dev/null \
    || die "Elasticsearch is not reachable on $ES_URL"
  es -X PUT "$ES_URL/_snapshot/emobase" -H 'Content-Type: application/json' \
    -d '{"type":"fs","settings":{"location":"/es-bk","compress":true}}' >/dev/null \
    || die "cannot register the snapshot repository (is es_bk writable by UID 1000?)"
  # A second run on the same day replaces that day's snapshot.
  es -X DELETE "$ES_URL/_snapshot/emobase/$SNAP" >/dev/null 2>&1 || true
  log "Elasticsearch: taking snapshot $SNAP"
  result=$(es -X PUT "$ES_URL/_snapshot/emobase/$SNAP?wait_for_completion=true" \
    -H 'Content-Type: application/json' \
    -d '{"indices":"*","include_global_state":true}') \
    || die "the Elasticsearch snapshot request failed"
  grep -q '"state":"SUCCESS"' <<<"$result" || die "the snapshot did not succeed: ${result:0:300}"
  log "Elasticsearch: ok"
fi

# --- Publish the folder atomically -------------------------------------------
( cd "$WORK" && { sha256sum mysql.sql.gz env.backup 2>/dev/null || shasum -a 256 mysql.sql.gz env.backup; } ) > "$WORK/SHA256SUMS"
DEST="$BACKUP_DIR/$TODAY"
[[ -d "$DEST" ]] && rm -rf "$DEST"
mv "$WORK" "$DEST"; WORK=""
log "wrote $DEST"

# --- Retention ---------------------------------------------------------------
weekday() { date -d "$1" +%u 2>/dev/null || date -j -f %Y-%m-%d "$1" +%u; }
days=$(find "$BACKUP_DIR" -maxdepth 1 -type d -name '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' -exec basename {} \; | sort -r)
keep=$(printf '%s\n' "$days" | head -n "$KEEP_DAILY")
weeks=0
for d in $days; do
  [[ $weeks -ge $KEEP_WEEKLY ]] && break
  if [[ "$(weekday "$d")" == "7" ]]; then keep+=$'\n'"$d"; weeks=$((weeks + 1)); fi
done
for d in $days; do
  if ! grep -qx "$d" <<<"$keep"; then
    rm -rf "${BACKUP_DIR:?}/$d"; log "retention: removed $d"
  fi
done
if [[ $SKIP_ES -eq 0 ]]; then
  for s in $(es "$ES_URL/_snapshot/emobase/daily_*" 2>/dev/null | grep -oE '"snapshot":"daily_[0-9-]+"' | cut -d'"' -f4); do
    if ! grep -qx "${s#daily_}" <<<"$keep"; then
      es -X DELETE "$ES_URL/_snapshot/emobase/$s" >/dev/null && log "retention: removed snapshot $s"
    fi
  done
fi

# --- Off-host copy -----------------------------------------------------------
if [[ -n "$RSYNC_TARGET" ]]; then
  log "rsync: copying to $RSYNC_TARGET"
  rsync -a --delete --exclude '.lock' --exclude '.*.partial' "$BACKUP_DIR/" "$RSYNC_TARGET/backups/" \
    || die "rsync of the backup folder failed"
  [[ $SKIP_ES -eq 1 ]] || rsync -a --delete "$INFRA_DIR/es_bk/" "$RSYNC_TARGET/es_bk/" \
    || die "rsync of es_bk failed"
  log "rsync: ok"
else
  log "note: BACKUP_RSYNC_TARGET is not set, so these backups exist only on this server"
fi
log "backup finished"
