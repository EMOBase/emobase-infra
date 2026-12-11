# `init.sh` reference

`init.sh` generates the checkout's `.env`. It configures the MySQL and
Elasticsearch runtime only. Keycloak runs in `emobase-portal-deploy` and uses
the `keycloak` database in this MySQL. This script does not create a realm,
an application database or any Elasticsearch index.

## Quick run

```bash
./init.sh
```

Every question shows a default. Press Enter to accept it. An invalid
interactive answer is rejected and the question is asked again. Values passed
as flags are validated once; an invalid flag stops the script.

## Prompt order

| Question | Default |
| --- | --- |
| Shared Docker network | `emobase-infra` |
| Elasticsearch host port | `9202` |

## Generated values

The script writes:

```dotenv
ELASTICSEARCH_HOST_PORT=...
EMOBASE_INFRA_NETWORK=...
MYSQL_ROOT_PASSWORD=...
ELASTICSEARCH_JAVA_OPTS="-Xms512m -Xmx512m"
ELASTICSEARCH_MEM_LIMIT=1g
```

`MYSQL_ROOT_PASSWORD` is generated. No realm, client, `coco` user, application
database or index is created here.

`ELASTICSEARCH_HOST_PORT` is bound to `127.0.0.1` only, for administration and
backup. Applications always use `elasticsearch:9200` on the shared network.
Raise `ELASTICSEARCH_JAVA_OPTS` and `ELASTICSEARCH_MEM_LIMIT` together when the
server has enough RAM; keep the limit above the heap size.

## Flags

| Flag | Meaning |
| --- | --- |
| `--elasticsearch-host-port PORT` | Loopback-only host port for Elasticsearch |
| `--infra-network NAME` | Shared Docker network |
| `-y`, `--yes` | Accept defaults without prompting |
| `-f`, `--force` | Overwrite an existing `.env` |
| `-p`, `--print` | Print the file instead of writing it |
| `-h`, `--help` | Show help |

## Examples

Local setup:

```bash
./init.sh
```

Unattended:

```bash
./init.sh --yes
```

## What to do next

1. Start infra:

   ```bash
   docker compose up -d --wait
   ```

2. Deploy the portal. It owns Keycloak, creates the `emobase-portal` realm and
   the first application database, and writes indices under the `genomics`
   prefix.
3. Deploy species stacks. Create their realm/client on the portal first, then
   run the species `init.sh` with those credentials. They write indices under
   their own `EMOBASE_ES_INDEX_PREFIX`.

See [DEPLOYMENT.md](https://github.com/EMOBase/emobase-docs/blob/main/DEPLOYMENT.md)
for the full order.
