#!/usr/bin/env bash
# =============================================================================
# migrate.sh - Database migration helper (dbmate wrapper)
# Usage:
#   ./scripts/migrate.sh <command> [environment]
#   ./scripts/migrate.sh [-u <database_url>] <command> [environment]
#   PGSERVICE=<service_name> ./scripts/migrate.sh <command> [environment]
#
# Connection resolution precedence (fail-fast if none resolves):
#   1. Explicit -u / --url flag
#   2. DATABASE_URL env var or .env.<env>
#   3. PGSERVICE env var or .env.<env> (resolved from PGSERVICEFILE /
#      ~/.pg_service.conf and optional PGPASSFILE / ~/.pgpass in memory)
#   4. DB_URI from .env.<env>
#   5. DB_USER / DB_PASSWORD / DB_HOST / DB_PORT / DB_NAME / PG_SSLMODE
#
# Safety guarantees:
#   - No hardcoded passwords or DSNs.
#   - Targeted key lookup from .env files (preserves '#' inside passwords).
#   - Password percent-encoding runs via env var (never exposed on argv/ps).
#   - Passes --no-dump-schema on up/rollback and explicit --url to dbmate
#     (prevents stale DBMATE_DATABASE_URL env vars from overriding target DB).
#   - The `create` command touches local files only and needs no credentials.
# =============================================================================
set -euo pipefail

URL_OVERRIDE=""
POSITIONAL=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        -u|--url)
            [ "$#" -ge 2 ] || { echo "ERROR: $1 requires a database URL" >&2; exit 2; }
            URL_OVERRIDE="$2"
            shift 2
            ;;
        -h|--help)
            sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            POSITIONAL+=("$1")
            shift
            ;;
    esac
done

COMMAND="${POSITIONAL[0]:-status}"
ENV="${POSITIONAL[1]:-development}"
CREATE_NAME="${POSITIONAL[2]:-}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
ENV_FILE="$PROJECT_DIR/.env.$ENV"

PY_CMD="python3"
command -v python3 >/dev/null 2>&1 || PY_CMD="python"

# Targeted key lookup (does not strip inline '#'; handles CRLF)
env_val() {
    [ -f "$ENV_FILE" ] || return 0
    local v
    v=$(grep -m1 -E "^$1=" "$ENV_FILE" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '\r' || true)
    printf '%s' "$v"
}

# Authoritative local credential fallback (gateway/.env)
gw_env_val() {
    local f="$PROJECT_DIR/gateway/.env"
    [ -f "$f" ] || return 0
    local v
    v=$(grep -m1 -E "^$1=" "$f" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '\r' || true)
    printf '%s' "$v"
}

# Resolve optional libpq PGSERVICE to a postgres:// URI strictly in memory
resolve_pgservice_url() {
    local svc="$1"
    local svc_file="${PGSERVICEFILE:-}"
    local pass_file="${PGPASSFILE:-}"
    if [ -n "$svc_file" ] && command -v cygpath >/dev/null 2>&1; then
        svc_file="$(cygpath -w "$svc_file")"
    fi
    if [ -n "$pass_file" ] && command -v cygpath >/dev/null 2>&1; then
        pass_file="$(cygpath -w "$pass_file")"
    fi
    env PGSERVICEFILE="$svc_file" PGPASSFILE="$pass_file" "$PY_CMD" - "$svc" <<'PYEOF'
import configparser, os, sys, urllib.parse

svc = sys.argv[1]
svc_file = os.environ.get("PGSERVICEFILE") or os.path.expanduser("~/.pg_service.conf")
if not os.path.isfile(svc_file):
    sys.exit(f"ERROR: PGSERVICEFILE not found for PGSERVICE={svc}: {svc_file}")

cp = configparser.ConfigParser(interpolation=None)
cp.read(svc_file, encoding="utf-8")
if not cp.has_section(svc):
    sys.exit(f"ERROR: Service [{svc}] not found in {svc_file}")

sec = cp[svc]
host = sec.get("host", "127.0.0.1")
port = sec.get("port", "5432")
dbname = sec.get("dbname", "app_db")
user = sec.get("user", "app_owner")
password = sec.get("password") or os.environ.get("PGPASSWORD", "")

if not password:
    pass_file = os.environ.get("PGPASSFILE") or os.path.expanduser("~/.pgpass")
    if os.path.isfile(pass_file):
        with open(pass_file, encoding="utf-8", errors="ignore") as fh:
            for raw in fh:
                line = raw.rstrip("\r\n")
                if not line or line.startswith("#"):
                    continue
                parts = []
                cur = []
                esc = False
                for ch in line:
                    if esc:
                        cur.append(ch)
                        esc = False
                    elif ch == "\\":
                        esc = True
                    elif ch == ":":
                        parts.append("".join(cur))
                        cur = []
                    else:
                        cur.append(ch)
                parts.append("".join(cur))
                if len(parts) != 5:
                    continue
                ph, pp, pd, pu, pw = parts
                if (ph in ("*", host)
                        and pp in ("*", port)
                        and pd in ("*", dbname)
                        and pu in ("*", user)):
                    password = pw
                    break

user_enc = urllib.parse.quote(user, safe="")
if password:
    auth = f"{user_enc}:{urllib.parse.quote(password, safe='')}@"
else:
    auth = f"{user_enc}@"

host_fmt = f"[{host}]" if ":" in host and not host.startswith("[") else host
db_enc = urllib.parse.quote(dbname, safe="")

q = {}
for k in ("sslmode", "sslrootcert", "sslcert", "sslkey", "application_name"):
    if sec.get(k):
        q[k] = sec.get(k)
if "sslmode" not in q:
    q["sslmode"] = os.environ.get("PG_SSLMODE", "disable")

qs = urllib.parse.urlencode(q)
print(f"postgres://{auth}{host_fmt}:{port}/{db_enc}?{qs}")
PYEOF
}

# Local file creation needs no DB credentials
if [ "$COMMAND" = "create" ]; then
    if [ -z "$CREATE_NAME" ]; then
        echo "Usage: $0 create <migration_name>" >&2
        exit 1
    fi
    echo "Creating migration: $CREATE_NAME"
    cd "$PROJECT_DIR/db"
    dbmate new "$CREATE_NAME"
    exit 0
fi

# Resolve DATABASE_URL per precedence contract
DATABASE_URL="${URL_OVERRIDE:-${DATABASE_URL:-$(env_val DATABASE_URL)}}"
if [ -z "$DATABASE_URL" ]; then
    PGSERVICE_VAL="${PGSERVICE:-$(env_val PGSERVICE)}"
    if [ -n "$PGSERVICE_VAL" ]; then
        DATABASE_URL="$(resolve_pgservice_url "$PGSERVICE_VAL")"
    fi
fi

if [ -z "$DATABASE_URL" ]; then
    DB_URI="$(env_val DB_URI)"
    DB_PASSWORD="${DB_PASSWORD:-$(gw_env_val DB_PASSWORD)}"
    DB_PASSWORD="${DB_PASSWORD:-$(env_val DB_PASSWORD)}"
    if [ -n "$DB_URI" ]; then
        DATABASE_URL="$DB_URI"
    elif [ -n "$DB_PASSWORD" ]; then
        DB_USER="${DB_USER:-$(env_val DB_USER)}"; DB_USER="${DB_USER:-app_owner}"
        DB_HOST="${DB_HOST:-$(env_val DB_HOST)}"; DB_HOST="${DB_HOST:-127.0.0.1}"
        DB_PORT="${DB_PORT:-$(env_val DB_PORT)}"; DB_PORT="${DB_PORT:-5432}"
        DB_NAME="${DB_NAME:-$(env_val DB_NAME)}"; DB_NAME="${DB_NAME:-app_db}"
        PG_SSLMODE="${PG_SSLMODE:-$(env_val PG_SSLMODE)}"; PG_SSLMODE="${PG_SSLMODE:-disable}"
        DB_PASSWORD_ENC=$(env DB_PASSWORD="$DB_PASSWORD" "$PY_CMD" -c \
            'import os, urllib.parse; print(urllib.parse.quote(os.environ["DB_PASSWORD"], safe=""))')
        DATABASE_URL="postgres://${DB_USER}:${DB_PASSWORD_ENC}@${DB_HOST}:${DB_PORT}/${DB_NAME}?sslmode=${PG_SSLMODE}"
    else
        echo "ERROR: Missing DB credentials. Provide -u/--url, DATABASE_URL, PGSERVICE, DB_URI, or DB_PASSWORD." >&2
        exit 2
    fi
fi

cd "$PROJECT_DIR/db"
MIGRATE_ARGS=(-d migrations/platform --url "$DATABASE_URL")

case "$COMMAND" in
    up)
        echo "Applying database migrations..."
        dbmate "${MIGRATE_ARGS[@]}" --no-dump-schema up
        ;;
    down|rollback)
        echo "Rolling back latest database migration..."
        dbmate "${MIGRATE_ARGS[@]}" --no-dump-schema rollback
        ;;
    status)
        echo "Database migration status:"
        dbmate "${MIGRATE_ARGS[@]}" status
        ;;
    *)
        echo "Usage: $0 [-u <url>] {up|down|status|create} <environment>" >&2
        exit 1
        ;;
esac
