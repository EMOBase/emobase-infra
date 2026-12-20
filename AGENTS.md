# Repository guidance

## `init.sh` modes

`init.sh` runs standalone and through `emobase`, which sets `EMOBASE_CLI=1`.

- Gate standalone-only hints, especially the closing `Next:` block, on
  `[[ "${EMOBASE_CLI:-}" != "1" ]]`. The CLI prints its own next step.
- Keep the generated `.env` summary lines in both modes; only the follow-up
  instructions are hidden.
- The same convention applies to `emobase-portal-deploy` and `emobase-deploy`.
  When you change it here, check both siblings in the same pass.

## Generated `.env`

The `.env` template is expanded by the shell. Do not put backticks in its
comments: they run as command substitution and print `command not found`.
Write the word plainly, for example `the keycloak database`.

## MySQL readiness

`mysqladmin ping` exits 0 even when authentication fails, so it must not be the
healthcheck: `docker compose up --wait` would release the stack while MySQL is
still initializing and the root password is not usable. Use
`mysqladmin status -h 127.0.0.1 -u root -p"$MYSQL_ROOT_PASSWORD"` instead.

`scripts/create-database.sh` and `scripts/drop-database.sh` share the password
check and run the SQL through the container's own `MYSQL_ROOT_PASSWORD`. Keep
both scripts in sync.

## Verification

In a scratch copy of the checkout:

```bash
EMOBASE_CLI=1 ./init.sh --yes   # summary only
./init.sh --yes                 # summary plus Next
```

Do this in a temporary copy so a real `.env` is not overwritten.

## Backups

`scripts/backup.sh` dumps the application databases (never `mysql`/`sys`, so a
restore cannot replace the root account) and takes the `daily_YYYY-MM-DD`
Elasticsearch snapshot; `scripts/backup-verify.sh` restores the newest dump into
a throwaway MySQL container. When you change what is backed up, change
`BACKUP.md` and run both scripts against a running local stack: a backup, a
retention run with `--keep-daily 1` over a few fake dated folders, and the
verify.

`scripts/install-backup-cron.sh` installs the cron job and must stay idempotent.
It owns the line after its `# emobase-backup:infra` marker and nothing else; test
it against a fake `crontab` (print, install twice, custom and bad schedule,
remove, empty crontab).
