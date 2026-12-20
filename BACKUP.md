# Backup and restore

Infra owns the shared MySQL and Elasticsearch data for every stack on the
server. Back them up together: Keycloak realms (data only — the Keycloak
container runs in the portal), the portal genomics data and every Directus
database live in MySQL, while the searchable biological data lives in
Elasticsearch.

The portal and species files are covered in the
[cross-repo backup guide](https://github.com/EMOBase/emobase-docs/blob/main/BACKUP.md).

## Automated backups

`scripts/backup.sh` takes the MySQL dump and the Elasticsearch snapshot in one
run, keeps a rolling history and optionally copies it to another machine. The
manual steps below stay the reference for what it does and for restoring.

```bash
cd infra
./scripts/backup.sh              # one backup now
./scripts/backup-verify.sh       # prove the newest one restores
```

Each run writes `backups/YYYY-MM-DD/` with:

| File | Content |
| --- | --- |
| `mysql.sql.gz` | every application database (Keycloak, portal, each Directus), not the `mysql`/`sys` system schemas, so a restore never touches the root account |
| `env.backup` | this checkout's `.env` (mode 600) |
| `SHA256SUMS` | checksums of the two files |

and the Elasticsearch snapshot `daily_YYYY-MM-DD` in `es_bk/`. Snapshots are
incremental, so `es_bk/` grows only by what changed. A dump that stops half way
fails the run, as does a snapshot that is not `SUCCESS`.

**Retention.** The newest 7 days and the newest 4 Sundays are kept; older
folders and their snapshots are removed. Change it with `--keep-daily` and
`--keep-weekly`, or `BACKUP_KEEP_DAILY` and `BACKUP_KEEP_WEEKLY` in `.env`.

**Schedule.** Install the nightly job (02:30, the server's time zone) as the
user that owns the checkout:

```bash
./scripts/install-backup-cron.sh                      # install or update
./scripts/install-backup-cron.sh --schedule "15 1 * * *"
./scripts/install-backup-cron.sh --print              # show only
./scripts/install-backup-cron.sh --remove
```

It is safe to run again: it replaces its own entry, adopts one added by hand and
leaves every other crontab line alone. To get failures by mail, add a
`MAILTO=you@example.org` line with `crontab -e`; the script exits non-zero and
prints the error.

**A second copy.** Backups on the server they protect do not survive losing it.
Set `BACKUP_RSYNC_TARGET=user@other-host:/path` in `.env` (key-based SSH, no
password prompt) and each successful run copies `backups/` and `es_bk/` there.
Without it the script says so on every run.

**Check that it restores.** `./scripts/backup-verify.sh` verifies the checksums,
restores the dump into a throwaway MySQL container, lists each database's table
count next to the live one, asks Elasticsearch to verify the repository and
checks that the day's snapshot is `SUCCESS`. Nothing live is touched. Run it
after the first backup and then about monthly.

**Not covered here.** This repository backs up only the shared MySQL and
Elasticsearch. The uploaded files and volumes of the portal and the species
stacks are in the [cross-repo backup guide](https://github.com/EMOBase/emobase-docs/blob/main/BACKUP.md).
Elasticsearch holds community phenotypes, GO annotations and publications that
exist nowhere else, so the snapshot matters even though most indices can be
rebuilt from uploads.

Prerequisites: `docker compose`, `curl` and `gzip` on the host, `es_bk/`
writable by UID 1000 (see below), and the stack running.

## MySQL

### Back up

From `infra/`:

```bash
docker compose exec -T mysql \
  sh -c 'exec mysqldump -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction --all-databases' \
  > emobase-mysql-$(date +%F).sql
```

`--single-transaction` gives a consistent snapshot of the InnoDB tables without
locking the server. The dump includes Keycloak, the portal database and every
Directus database. (`scripts/backup.sh` dumps the same databases with
`--databases`, leaving out the system schemas; both restore with the command
below.)

### Restore

The import must run while the portal (which runs Keycloak) and the species
stacks are stopped, but MySQL must be running.

1. Stop all application stacks with `emobase down`.
2. Start only MySQL:

   ```bash
   cd infra
   docker compose up -d --wait mysql
   ```

3. Import the dump:

   ```bash
   docker compose exec -T mysql \
     sh -c 'exec mysql -uroot -p"$MYSQL_ROOT_PASSWORD"' \
     < emobase-mysql-DATE.sql
   ```

4. If you are restoring only MySQL, start the stacks with `emobase up`. For a
   full restore, continue with Elasticsearch first.

The dump replaces the tables it contains. Databases created after the backup
remain. For a clean restore, replace the `mysql-data` volume before step 3:

```bash
docker compose stop mysql
docker compose rm -f mysql
docker volume rm emobase-infra_mysql-data
docker compose up -d --wait mysql
```

This is destructive. The volume names assume the default project name
(`emobase-infra`); check `docker volume ls` if it was changed.

## Elasticsearch

### Back up

From `infra/`, with the Elasticsearch container running. The snapshot
repository is `./es_bk`. The container runs as UID 1000, so make the bind mount
writable first, then register the repository and take a snapshot:

```bash
sudo chown -R 1000:1000 es_bk

curl -X PUT "http://127.0.0.1:${ELASTICSEARCH_HOST_PORT:-9202}/_snapshot/emobase" \
  -H "Content-Type: application/json" \
  -d '{"type":"fs","settings":{"location":"/es-bk","compress":true}}'

curl -X PUT "http://127.0.0.1:${ELASTICSEARCH_HOST_PORT:-9202}/_snapshot/emobase/full_$(date +%F)?wait_for_completion=true" \
  -H "Content-Type: application/json" \
  -d '{"indices":"*","include_global_state":true}'
```

The snapshot files are written to `es_bk/` on the host. Keep that directory
with the backup. `9202` is the default port; adjust it if
`ELASTICSEARCH_HOST_PORT` was changed.

### Restore

A snapshot can only restore into a cluster that does not already have those
indices open. For a full restore:

1. Keep the application stacks stopped; if they are running, run `emobase down`.
2. Copy the backed-up `es_bk/` directory back to `infra/es_bk/`.
3. Stop Elasticsearch, remove its data volume and start an empty cluster:

   ```bash
   cd infra
   docker compose stop elasticsearch
   docker compose rm -f elasticsearch
   docker volume rm emobase-infra_es-data
   docker compose up -d --wait elasticsearch
   ```

   This is destructive and uses the default project name; check
   `docker volume ls` if it was changed.

4. Make `es_bk` writable and register the repository in the new cluster:

   ```bash
   sudo chown -R 1000:1000 es_bk

   curl -X PUT "http://127.0.0.1:${ELASTICSEARCH_HOST_PORT:-9202}/_snapshot/emobase" \
     -H "Content-Type: application/json" \
     -d '{"type":"fs","settings":{"location":"/es-bk","compress":true}}'
   ```

5. Restore the snapshot:

   ```bash
   curl -X POST "http://127.0.0.1:${ELASTICSEARCH_HOST_PORT:-9202}/_snapshot/emobase/full_DATE/_restore?wait_for_completion=true" \
     -H "Content-Type: application/json" \
     -d '{"indices":"*","include_global_state":true}'
   ```

6. When following the full cross-repo restore, stop here: start the stacks only
   after the files and volumes are restored. If you are restoring databases
   only, run `emobase up`.

`include_global_state` also restores index templates and cluster state. Use
`false` if you only want the indices; then recreate the templates with
`es:migrate`.

If you keep the existing cluster instead of replacing its data volume, delete or
close the conflicting indices first. To restore only some indices, replace
`"indices": "*"` with a pattern such as `"genomics-*"`.

## What to keep with the database backups

- This checkout's `.env` (MySQL password and network)
- The portal's `.env` (Keycloak URLs, admin credentials, realm/client secrets)
- The `mysql-data` and `es-data` volumes, if you copy volumes instead of using
  the logical dump and snapshot
- The contents of `es_bk/`
