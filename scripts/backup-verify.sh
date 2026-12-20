#!/usr/bin/env bash
# Prove that the newest backup can be restored, without touching live data.
#
# Usage:
#   ./scripts/backup-verify.sh [--dir DIR] [--date YYYY-MM-DD]
#
# It checks the folder's checksums, restores mysql.sql.gz into a throwaway
# MySQL container (no published ports, removed afterwards) and lists each
# database's table count next to the live server's. It then asks
# Elasticsearch to verify the snapshot repository and checks that the day's
# snapshot is SUCCESS and lists the indices it holds.
#
# Tables added since the backup are expected, so only a live database that is
# missing from the backup, or a dump that restores to nothing, fails the run.
# Run it after the first backup and then now and then (for example monthly).

set -euo pipefail

cd "$(dirname "$0")/.."
INFRA_DIR=$PWD

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

[[ -f .env ]] || die ".env not found. Run ./init.sh first."
read_env_value() {
  local v; v=$(grep -E "^$2=" "$1" | tail -n1 | cut -d= -f2- | tr -d '\r' || true)
  v=${v#\"}; v=${v%\"}; v=${v#\'}; v=${v%\'}; printf '%s\n' "$v"
}
BACKUP_DIR="${BACKUP_DIR:-$(read_env_value .env BACKUP_DIR)}"
BACKUP_DIR="${BACKUP_DIR:-$INFRA_DIR/backups}"
ES_PORT=$(read_env_value .env ELASTICSEARCH_HOST_PORT); ES_PORT=${ES_PORT:-9202}
DATE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir) BACKUP_DIR="${2:?--dir needs a value}"; shift 2 ;;
    --date) DATE="${2:?--date needs a value}"; shift 2 ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
ES_URL="http://127.0.0.1:${ES_PORT}"

[[ -d "$BACKUP_DIR" ]] || die "no backup folder at $BACKUP_DIR"
[[ -n "$DATE" ]] || DATE=$(find "$BACKUP_DIR" -maxdepth 1 -type d -name '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' -exec basename {} \; | sort | tail -n1)
[[ -n "$DATE" ]] || die "no dated backup folder in $BACKUP_DIR"
DIR="$BACKUP_DIR/$DATE"
[[ -d "$DIR" ]] || die "no backup for $DATE"
log "verifying $DIR"

( cd "$DIR" && { sha256sum -c SHA256SUMS >/dev/null 2>&1 || shasum -a 256 -c SHA256SUMS >/dev/null 2>&1; } ) \
  || die "checksums do not match: the backup files changed or are damaged"
log "checksums: ok"

# --- MySQL: restore into a scratch server -------------------------------------
IMAGE=$(docker compose config --images 2>/dev/null | grep -m1 '^mysql:' || echo mysql:8.0)
NAME="emobase-backup-verify-$$"
PW="verify-$$-$RANDOM"
cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

docker run -d --name "$NAME" -e MYSQL_ROOT_PASSWORD="$PW" "$IMAGE" >/dev/null
log "MySQL: waiting for the scratch server"
ready=0
for _ in $(seq 1 90); do
  # The image restarts mysqld once after initialising; two successes in a row
  # over TCP mean it is the final server.
  if docker exec "$NAME" mysqladmin status -h 127.0.0.1 -uroot -p"$PW" --silent >/dev/null 2>&1; then
    sleep 3
    docker exec "$NAME" mysqladmin status -h 127.0.0.1 -uroot -p"$PW" --silent >/dev/null 2>&1 && { ready=1; break; }
  fi
  sleep 2
done
[[ $ready -eq 1 ]] || die "the scratch MySQL did not become ready"

log "MySQL: restoring mysql.sql.gz"
gzip -dc "$DIR/mysql.sql.gz" | docker exec -i "$NAME" mysql -uroot -p"$PW" 2>/dev/null \
  || die "the dump failed to restore"

counts_sql="SELECT table_schema, COUNT(*) FROM information_schema.tables
            WHERE table_schema NOT IN ('mysql','sys','information_schema','performance_schema')
            GROUP BY table_schema ORDER BY table_schema"
restored=$(docker exec "$NAME" mysql -uroot -p"$PW" -N -B -e "$counts_sql" 2>/dev/null)
live=$(docker compose exec -T mysql sh -c "mysql -uroot -p\"\$MYSQL_ROOT_PASSWORD\" -N -B -e \"$counts_sql\" 2>/dev/null")
[[ -n "$restored" ]] || die "the restored server has no application databases"

status=0
printf '%-28s %10s %10s\n' database 'tables(bk)' 'tables(live)'
while read -r db n; do
  [[ -n "$db" ]] || continue
  now=$(awk -v d="$db" '$1==d {print $2}' <<<"$live")
  printf '%-28s %10s %10s\n' "$db" "$n" "${now:--}"
done <<<"$restored"
while read -r db n; do
  [[ -n "$db" ]] || continue
  awk -v d="$db" '$1==d {f=1} END{exit !f}' <<<"$restored" || { log "ERROR: database $db is live but missing from the backup" >&2; status=1; }
done <<<"$live"
[[ $status -eq 0 ]] || die "the restored MySQL does not match the live databases"
log "MySQL: ok (restored into a scratch server and removed again)"

# --- Elasticsearch ------------------------------------------------------------
if curl -fsS "$ES_URL/_snapshot/emobase" >/dev/null 2>&1; then
  curl -fsS -X POST "$ES_URL/_snapshot/emobase/_verify" >/dev/null || die "Elasticsearch cannot verify the snapshot repository"
  info=$(curl -fsS "$ES_URL/_snapshot/emobase/daily_${DATE}") || die "no Elasticsearch snapshot daily_${DATE}"
  grep -q '"state":"SUCCESS"' <<<"$info" || die "snapshot daily_${DATE} is not SUCCESS"
  n=$(grep -o '"indices":\[[^]]*\]' <<<"$info" | head -n1 | tr ',' '\n' | grep -c '"')
  log "Elasticsearch: ok, snapshot daily_${DATE} holds $n indices"
else
  log "Elasticsearch: no snapshot repository on $ES_URL (backup run with --skip-es?), skipped"
fi
log "verification passed for $DATE"
