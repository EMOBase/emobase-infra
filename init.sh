#!/usr/bin/env bash
# Generate a .env file for the shared EMOBase infrastructure.
#
# Usage:
#   ./init.sh
#   ./init.sh --yes
#   ./init.sh --print > .env
#
# The script only writes .env. Starting the stack is documented in README.md.

set -eo pipefail

PASSWORD_LENGTH=24
FORCE=false
YES=false
PRINT=false
INFRA_NETWORK=
ELASTICSEARCH_HOST_PORT=

DEFAULT_INFRA_NETWORK="emobase-infra"
DEFAULT_ELASTICSEARCH_HOST_PORT=9202

fatal() {
  >&2 echo "❌ $1"
  exit 1
}

# ask VAR "label" "default" [VALIDATOR] [ERROR]
# Keeps an explicit flag or discovered value; otherwise asks with a default.
# --yes uses the default without prompting. An invalid explicit or default
# value is fatal; an invalid interactive answer is rejected and asked again.
# A non-terminal without --yes aborts instead of silently generating a
# configuration nobody confirmed.
ask() {
  local var="$1" label="$2" default="$3" validator="${4:-}" error="${5:-Invalid value}" value
  if [[ -n "${!var:-}" ]]; then
    if [[ -n "$validator" ]] && ! "$validator" "${!var}"; then
      fatal "$error"
    fi
    return 0
  fi
  if [[ "$YES" == true ]]; then
    printf -v "$var" '%s' "$default"
    if [[ -n "$validator" ]] && ! "$validator" "$default"; then
      fatal "$error"
    fi
    return 0
  fi
  if [[ ! -t 0 ]]; then
    fatal "Cannot ask for ${label}: stdin is not a terminal. Pass --yes or the matching option."
  fi
  while true; do
    if [[ -n "$default" ]]; then
      read -rp "${label} [${default}]: " value
    else
      read -rp "${label}: " value
    fi
    value="${value:-$default}"
    if [[ -z "$validator" ]] || "$validator" "$value"; then
      printf -v "$var" '%s' "$value"
      return 0
    fi
    >&2 echo "❌ $error"
  done
}

valid_network() {
  [[ "$1" =~ ^[a-zA-Z0-9_.-]+$ ]]
}

valid_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

valid_elasticsearch_port() {
  valid_port "$1"
}

# detect_host_ip prints the address used for the default route. It is the
# server's reachable interface address, not necessarily its internet-facing
# address when the host is behind NAT.
generate_secret_key() {
  length="${1:-32}"
  local key # Needed to avoid pipefail
  key=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$length" || true)
  echo "$key"
}

generate_password() {
  length="${1:-$PASSWORD_LENGTH}"

  upper=$(LC_ALL=C tr -dc 'A-Z' </dev/urandom | head -c1 || true)
  lower=$(LC_ALL=C tr -dc 'a-z' </dev/urandom | head -c1 || true)
  digit=$(LC_ALL=C tr -dc '0-9' </dev/urandom | head -c1 || true)
  # "+" is deliberately excluded: emobase-genomics builds a MySQL DSN from
  # these values, and golang-migrate url.QueryUnescape()s "+" into a space.
  symbol=$(LC_ALL=C tr -dc '_=-' </dev/urandom | head -c1 || true)

  rest_length=$((length - 4))
  rest=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$rest_length" || true)

  # Shuffle safely using awk (portable)
  printf "%s\n" "$upper$lower$digit$symbol$rest" | \
    awk 'BEGIN{srand()} {for(i=1;i<=length;i++) a[i]=substr($0,i,1)}
         END{for(i=1;i<=length;i++){j=int(rand()*length)+1; tmp=a[i]; a[i]=a[j]; a[j]=tmp}
             for(i=1;i<=length;i++) printf a[i]; printf "\n"}'
}

usage() {
  echo "Usage: $0 [-f|--force] [-p|--print] [-y|--yes] [--infra-network NAME] [--elasticsearch-host-port PORT]"
  echo "Without options, asks each value in order and shows its default."
  echo "  --infra-network     Docker network shared with the deploy stacks (default: ${DEFAULT_INFRA_NETWORK})"
  echo "  --elasticsearch-host-port"
  echo "                      Loopback-only host port for Elasticsearch"
  echo "                      (default: ${DEFAULT_ELASTICSEARCH_HOST_PORT})"
  echo "  -f, --force         Overwrite an existing .env file"
  echo "  -y, --yes           Use defaults without prompting (secrets are still generated)"
  echo "  -p, --print         Print the generated .env to stdout instead of writing it"
  echo "  -h, --help          Show this help"
}

# Read a value from a dotenv file without sourcing it.
read_env_value() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 1
  local value
  value=$(grep -E "^${key}=" "$file" | tail -n1 | cut -d= -f2- | tr -d '\r') || return 1
  [[ -n "$value" ]] || return 1
  echo "$value"
}

# Parse arguments
while [[ $# -gt 0 ]]; do
  case $1 in
    --infra-network)
      INFRA_NETWORK="$2"
      shift 2
      ;;
    --elasticsearch-host-port)
      ELASTICSEARCH_HOST_PORT="$2"
      shift 2
      ;;
    -f|--force)
      FORCE=true
      shift
      ;;
    -y|--yes)
      YES=true
      shift
      ;;
    -p|--print)
      PRINT=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage
      exit 1
      ;;
  esac
done

if [[ "$PRINT" != true ]]; then
  if [[ -f .env ]] && [[ "$FORCE" != true ]]; then
    echo "⚠️  .env file already exists. Use -f to overwrite."
    exit 1
  fi
fi

# Ask for inputs
ask INFRA_NETWORK "🔌 Shared Docker network" "$DEFAULT_INFRA_NETWORK" \
  valid_network "EMOBASE_INFRA_NETWORK contains invalid characters"

ask ELASTICSEARCH_HOST_PORT "🔌 Loopback host port for Elasticsearch" "$DEFAULT_ELASTICSEARCH_HOST_PORT" \
  valid_elasticsearch_port "ELASTICSEARCH_HOST_PORT must be a number between 1 and 65535"

ENV_CONTENT="# ── Shared Docker network ───────────────────────────────────────────────────
# Name of the Docker network shared with the local portal and species stacks.
# Keep the same value in the three .env files on this server.
EMOBASE_INFRA_NETWORK=${INFRA_NETWORK}

# Loopback-only host port for Elasticsearch administration and backup.
# Applications reach the shared instance at elasticsearch:9200.
ELASTICSEARCH_HOST_PORT=${ELASTICSEARCH_HOST_PORT}

# ── Secrets ─────────────────────────────────────────────────────────────────
# Generated by init.sh. Keep this file private.
#
# MYSQL_ROOT_PASSWORD is copied into the deploy stacks' .env. Keycloak runs in
# the portal stack and uses the keycloak database created by mysql/init.sql.
MYSQL_ROOT_PASSWORD=$(generate_password)

# ── Runtime ─────────────────────────────────────────────────────────────────
# Shared Elasticsearch heap and container limit. Raise both together when the
# server has enough RAM; keep the container limit above the heap size.
ELASTICSEARCH_JAVA_OPTS=\"-Xms512m -Xmx512m\"
ELASTICSEARCH_MEM_LIMIT=1g"

if [[ "$PRINT" == true ]]; then
  echo "$ENV_CONTENT"
  exit 0
fi

printf '%s\n' "$ENV_CONTENT" > .env
chmod 600 .env

>&2 echo "✅ .env file generated successfully"
>&2 echo "   Elasticsearch:  127.0.0.1:${ELASTICSEARCH_HOST_PORT}"
>&2 echo "   Infra network:  ${INFRA_NETWORK}"
# When init.sh runs through the CLI, the CLI prints the next step
# (emobase up or emobase bootstrap). Keep the manual steps for standalone runs
# so the two do not both say "Next:".
if [[ "${EMOBASE_CLI:-}" != "1" ]]; then
  >&2 echo
  >&2 echo "Next:"
  >&2 echo "  1. Review .env (secrets, network, heap/memory limits)."
  >&2 echo "  2. docker compose up -d --wait"
  >&2 echo "  3. Deploy the portal with the portal checkout's init.sh."
  >&2 echo "     The portal creates and owns Keycloak and its realm."
  >&2 echo "  4. For each species, create its realm/client on the portal,"
  >&2 echo "     then run that checkout's init.sh with those credentials."
fi
