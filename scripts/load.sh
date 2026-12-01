#!/usr/bin/env bash
# Load a demo into a ClickHouse service: drop and recreate the demo's database,
# run schema.sql, then data/generate.sql, then print the row count of each table.
# With --dry-run, only run queries.sql against the loaded database.
#
# Usage: scripts/load.sh [--dry-run] <slug>
#        scripts/load.sh --help
#
# Connection settings, from the environment first, then from demos/<slug>/.env:
#   CLICKHOUSE_HOST      required, for example your-service.clickhouse.cloud
#   CLICKHOUSE_PORT      default 9440 (native protocol over TLS)
#   CLICKHOUSE_USER      default "default"
#   CLICKHOUSE_PASSWORD  if neither sets it and this is a terminal, you are asked for it
#   CLICKHOUSE_SECURE    default 1 (TLS); 0 only for a local test server
#   CLICKHOUSE_BIN       optional path to the clickhouse binary
#
# The password is never printed and never put on a command line: it reaches
# clickhouse client through the CLICKHOUSE_PASSWORD environment variable.
# Works with bash 3.2 (macOS) and later.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

usage() {   # the comment block at the top of this file
    awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "${BASH_SOURCE[0]}"
}

die() {
    echo "load.sh: $*" >&2
    exit 1
}

# --- arguments ---------------------------------------------------------------
DRY_RUN=0
SLUG=""
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        -h|--help) usage; exit 0 ;;
        -*) die "unknown option: $1 (see --help)" ;;
        *) [ -z "$SLUG" ] || die "only one demo slug, please (see --help)"; SLUG=$1 ;;
    esac
    shift
done
[ -n "$SLUG" ] || { usage >&2; exit 2; }
case "$SLUG" in
    *[!a-z0-9-]*|-*) die "invalid slug '$SLUG': use the folder name under demos/, e.g. ecommerce-clickstream" ;;
esac

DEMO="$ROOT/demos/$SLUG"
[ -d "$DEMO" ] || die "no demo folder demos/$SLUG"
for f in schema.sql data/generate.sql queries.sql; do
    [ -f "$DEMO/$f" ] || die "demos/$SLUG/$f is missing"
done

# The database comes from the first "CREATE DATABASE IF NOT EXISTS <db>" in
# schema.sql and must be demo_<slug with underscores>, so this script can only
# ever drop a demo's own database.
DB=$(grep -m1 -oiE 'CREATE DATABASE IF NOT EXISTS [A-Za-z0-9_]+' "$DEMO/schema.sql" | awk '{print $NF}' || true)
EXPECTED_DB="demo_$(printf '%s' "$SLUG" | tr '-' '_')"
[ -n "$DB" ] || die "demos/$SLUG/schema.sql has no 'CREATE DATABASE IF NOT EXISTS <db>'"
[ "$DB" = "$EXPECTED_DB" ] || die "schema.sql creates '$DB', expected '$EXPECTED_DB'; refusing to continue"

# --- connection settings -----------------------------------------------------
# Read KEY=value lines from the .env file without executing it. Only the
# CLICKHOUSE_* keys below are used, and a key already set in the environment wins.
read_env_file() {
    local file=$1 line key value n=0 current
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        line=${line%$'\r'}
        line=${line#"${line%%[![:space:]]*}"}          # trim leading spaces
        case "$line" in ''|'#'*) continue ;; esac
        line=${line#export }
        case "$line" in
            *=*) ;;
            *) echo "load.sh: warning: $file line $n is not KEY=value; ignored" >&2; continue ;;
        esac
        key=${line%%=*}
        key=${key%"${key##*[![:space:]]}"}               # trim trailing spaces
        value=${line#*=}
        value=${value#"${value%%[![:space:]]*}"}       # trim leading spaces
        case "$value" in
            \"*\") value=${value#\"}; value=${value%\"} ;;
            \'*\') value=${value#\'}; value=${value%\'} ;;
            *) value=${value%"${value##*[![:space:]]}"} ;; # unquoted: trim trailing spaces
        esac
        case "$key" in
            CLICKHOUSE_HOST|CLICKHOUSE_PORT|CLICKHOUSE_USER|CLICKHOUSE_PASSWORD|CLICKHOUSE_SECURE)
                eval "current=\${$key:-}"
                if [ -z "$current" ]; then
                    printf -v "$key" '%s' "$value"
                    printf -v "${key}_SRC" '%s' "demos/$SLUG/.env"
                fi ;;
        esac
    done < "$file"
}

# Remember where each setting came from, to print it (never the password itself).
for key in CLICKHOUSE_HOST CLICKHOUSE_PORT CLICKHOUSE_USER CLICKHOUSE_PASSWORD CLICKHOUSE_SECURE; do
    eval "current=\${$key:-}"
    if [ -n "$current" ]; then src=environment; else src=default; fi
    printf -v "${key}_SRC" '%s' "$src"
done
ENV_FILE="$DEMO/.env"
[ ! -f "$ENV_FILE" ] || read_env_file "$ENV_FILE"

CLICKHOUSE_HOST=${CLICKHOUSE_HOST:-}
CLICKHOUSE_PORT=${CLICKHOUSE_PORT:-9440}
CLICKHOUSE_USER=${CLICKHOUSE_USER:-default}
CLICKHOUSE_PASSWORD=${CLICKHOUSE_PASSWORD:-}
CLICKHOUSE_SECURE=${CLICKHOUSE_SECURE:-1}

[ -n "$CLICKHOUSE_HOST" ] || die "CLICKHOUSE_HOST is not set (environment or demos/$SLUG/.env)"
case "$CLICKHOUSE_PORT" in ''|*[!0-9]*) die "CLICKHOUSE_PORT must be a number" ;; esac

if [ -z "$CLICKHOUSE_PASSWORD" ]; then
    if [ -t 0 ]; then
        read -r -s -p "Password for $CLICKHOUSE_USER at $CLICKHOUSE_HOST: " CLICKHOUSE_PASSWORD || true
        echo >&2
        CLICKHOUSE_PASSWORD_SRC=prompt
    fi
    [ -n "$CLICKHOUSE_PASSWORD" ] || die "CLICKHOUSE_PASSWORD is not set (environment or demos/$SLUG/.env)"
fi
export CLICKHOUSE_USER CLICKHOUSE_PASSWORD   # clickhouse client reads both from the environment

# --- clickhouse client -------------------------------------------------------
if [ -n "${CLICKHOUSE_BIN:-}" ]; then
    CH=("$CLICKHOUSE_BIN" client)
elif command -v clickhouse > /dev/null 2>&1; then
    CH=(clickhouse client)
elif [ -x "$ROOT/clickhouse" ]; then
    CH=("$ROOT/clickhouse" client)
elif command -v clickhouse-client > /dev/null 2>&1; then
    CH=(clickhouse-client)
else
    die "clickhouse not found: install it with 'curl https://clickhouse.com/ | sh' or set CLICKHOUSE_BIN"
fi

# Host and port go on the command line: with --port given, clickhouse client
# 26.11 ignores CLICKHOUSE_HOST. User and password come from the environment.
CH+=(--host "$CLICKHOUSE_HOST" --port "$CLICKHOUSE_PORT")
case "$CLICKHOUSE_SECURE" in
    0|false|no) ;;
    *) CH+=(--secure) ;;
esac
ch() { "${CH[@]}" "$@"; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/load.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

row_counts() {
    ch --format PrettyCompactMonoBlock -q "
        SELECT name AS table, total_rows AS rows, formatReadableQuantity(total_rows) AS readable,
               formatReadableSize(total_bytes) AS on_disk
        FROM system.tables
        WHERE database = '$DB' AND total_rows IS NOT NULL
        ORDER BY total_rows DESC, name"
}

# --- run ---------------------------------------------------------------------
echo "Demo:       $SLUG (database $DB)"
echo "Service:    $CLICKHOUSE_HOST:$CLICKHOUSE_PORT as $CLICKHOUSE_USER"
echo "Settings:   host from $CLICKHOUSE_HOST_SRC, port from $CLICKHOUSE_PORT_SRC, user from $CLICKHOUSE_USER_SRC, password from $CLICKHOUSE_PASSWORD_SRC (not shown)"
VERSION=$(ch -q "SELECT version()") || die "cannot connect to $CLICKHOUSE_HOST:$CLICKHOUSE_PORT as $CLICKHOUSE_USER"
echo "Connected:  ClickHouse $VERSION"

if [ "$DRY_RUN" = 1 ]; then
    EXISTS=$(ch -q "SELECT count() FROM system.databases WHERE name = '$DB'")
    [ "$EXISTS" = 1 ] || die "database $DB does not exist on this service; run 'scripts/load.sh $SLUG' first"
    echo
    echo "Dry run: running demos/$SLUG/queries.sql (results discarded)"
    row_counts
    if ! ch --time --format Null --queries-file "$DEMO/queries.sql" 2> "$TMP/times"; then
        cat "$TMP/times" >&2
        die "a query in queries.sql failed (above)"
    fi
    # Pair each elapsed time with the "-- Qn. <title>" comment of its query.
    grep -E '^-- Q[0-9]+\.' "$DEMO/queries.sql" | sed -E 's/^-- //' > "$TMP/labels" || true
    grep -E '^[0-9]+(\.[0-9]+)?$' "$TMP/times" > "$TMP/elapsed" || true
    n_labels=$(($(wc -l < "$TMP/labels")))     # $((...)) drops the spaces macOS wc adds
    n_times=$(($(wc -l < "$TMP/elapsed")))
    if [ "$n_labels" -eq "$n_times" ]; then
        paste -d '|' "$TMP/elapsed" "$TMP/labels" | awk -F '|' '{ printf "  %8.3f s  %s\n", $1, $2 }'
    else
        sed 's/^/  /; s/$/ s/' "$TMP/elapsed"
    fi
    awk '{ total += $1; n++ } END { printf "All %d queries ran: %.3f s in total.\n", n, total }' "$TMP/elapsed"
    exit 0
fi

echo
echo "Dropping and recreating database $DB"
ch -q "DROP DATABASE IF EXISTS $DB SYNC" || die "could not drop $DB (above)"

START=$SECONDS
echo "Running demos/$SLUG/schema.sql"
ch --queries-file "$DEMO/schema.sql" || die "schema.sql failed (above)"

echo "Running demos/$SLUG/data/generate.sql (this is the long step)"
ch --format PrettyCompactMonoBlock --queries-file "$DEMO/data/generate.sql" \
    || die "data/generate.sql failed (above); $DB is partly loaded, run this script again to start over"
echo "Loaded in $((SECONDS - START)) s."

echo
echo "Row counts in $DB:"
row_counts
echo
echo "Next: scripts/load.sh --dry-run $SLUG runs every query once as a check."
