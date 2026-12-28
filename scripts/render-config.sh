#!/usr/bin/env bash
# =============================================================================
# render-config.sh - Deterministic single-source configuration renderer
# Usage:
#   bash scripts/render-config.sh development [render_dir]
#   bash scripts/render-config.sh production /run/<project> --openbao
#
# Modes:
#   development : Renders infra/pigsty.yml.tpl -> <render_dir>/pigsty.yml using
#                 safe defaults from .env.example (zero real secrets). CI asserts
#                 `diff -u infra/pigsty.yml <render_dir>/pigsty.yml` is empty.
#   staging / production (--openbao):
#                 Reads secrets from OpenBao KV v2 via `bao kv get -format=json`
#                 from <BAO_KV_MOUNT>/<project>/<env>/{db,gateway,logto,infra}
#                 plus optional space-separated EXTRA_BAO_PATHS (e.g.
#                 "integrations storage") and renders config files into a 0600
#                 tmpfs directory (never committed to disk/git).
#
# Optional env vars:
#   PROJECT_NAME     Project namespace (default: omnipg)
#   BAO_KV_MOUNT     OpenBao KV v2 mount path (default: secret)
#   EXTRA_BAO_PATHS  Optional extra KV suffixes (default: empty)
#   PG_SSLMODE       PostgreSQL sslmode for generated URIs (default: disable;
#                    use verify-full for cross-host PostgreSQL connections)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

ENV="${1:-development}"
RENDER_DIR="${2:-$PROJECT_DIR/.deploy-render}"
USE_OPENBAO=false
if [ "${3:-}" = "--openbao" ]; then
    USE_OPENBAO=true
fi

PROJECT_NAME="${PROJECT_NAME:-omnipg}"
BAO_KV_MOUNT="${BAO_KV_MOUNT:-secret}"
EXTRA_BAO_PATHS="${EXTRA_BAO_PATHS:-}"
PG_SSLMODE="${PG_SSLMODE:-disable}"

validate_ident() {
    local label="$1" val="$2"
    if [[ ! "$val" =~ ^[a-z][a-z0-9_-]{0,31}$ ]]; then
        echo "ERROR: Invalid ${label}: '${val}'" >&2
        exit 1
    fi
}

ENV_FILE="$PROJECT_DIR/.env.$ENV"
if [ ! -f "$ENV_FILE" ]; then
    if [ "$ENV" = "development" ] && [ -f "$PROJECT_DIR/.env.example" ]; then
        ENV_FILE="$PROJECT_DIR/.env.example"
    else
        echo "ERROR: Environment template not found: $ENV_FILE" >&2
        exit 1
    fi
fi

mkdir -p "$RENDER_DIR"
chmod 700 "$RENDER_DIR" 2>/dev/null || true

PY_CMD="python3"
command -v python3 >/dev/null 2>&1 || PY_CMD="python"

TMP_BAO_JSON=""
cleanup_tmp() {
    if [ -n "$TMP_BAO_JSON" ] && [ -f "$TMP_BAO_JSON" ]; then
        rm -f "$TMP_BAO_JSON"
    fi
}
trap cleanup_tmp EXIT

# 1) Optional OpenBao KV v2 secret loader (writes strictly to process memory)
if $USE_OPENBAO; then
    command -v bao >/dev/null 2>&1 || { echo "ERROR: bao CLI not found for --openbao mode" >&2; exit 1; }
    validate_ident "PROJECT_NAME" "$PROJECT_NAME"
    validate_ident "BAO_KV_MOUNT" "$BAO_KV_MOUNT"
    TMP_BAO_JSON="$(mktemp "${TMPDIR:-/tmp}/bao_check.XXXXXX")"
    chmod 600 "$TMP_BAO_JSON" 2>/dev/null || true
    # shellcheck disable=SC2086
    for suffix in db gateway logto infra $EXTRA_BAO_PATHS; do
        validate_ident "BAO_PATH_SUFFIX" "$suffix"
        BAO_PATH="${BAO_KV_MOUNT}/${PROJECT_NAME}/${ENV}/${suffix}"
        if bao kv get -format=json "$BAO_PATH" >"$TMP_BAO_JSON" 2>/dev/null; then
            TMP_BAO_JSON_PY="$TMP_BAO_JSON"
            if command -v cygpath >/dev/null 2>&1; then
                TMP_BAO_JSON_PY="$(cygpath -w "$TMP_BAO_JSON")"
            fi
            eval "$("$PY_CMD" - "$TMP_BAO_JSON_PY" <<'PYEOF'
import json, shlex, sys
data = json.load(open(sys.argv[1], encoding="utf-8")).get("data", {}).get("data", {})
for k, v in data.items():
    if v is not None:
        print(f"export {k}={shlex.quote(str(v))}")
PYEOF
)"
            : > "$TMP_BAO_JSON"
        else
            : > "$TMP_BAO_JSON"
            echo "WARN: OpenBao path not found (skipping): $BAO_PATH" >&2
        fi
    done
    rm -f "$TMP_BAO_JSON"
    TMP_BAO_JSON=""
fi

# 2) Load template defaults for variables not already set in env / OpenBao
while IFS='=' read -r key val; do
    key="${key%%[[:space:]]*}"
    [ -z "$key" ] && continue
    [[ "$key" == \#* ]] && continue
    val="${val%\"}"; val="${val#\"}"
    val="${val%\'}"; val="${val#\'}"
    if [ -z "${!key+x}" ]; then
        export "$key=$val"
    fi
done < "$ENV_FILE"

export PROJECT_NAME="${PROJECT_NAME:-omnipg}"
export PIGSTY_REGION="${PIGSTY_REGION:-default}"
export PG_VERSION="${PG_VERSION:-19}"
export CRON_TIMEZONE="${CRON_TIMEZONE:-UTC}"
export PG_SSLMODE="${PG_SSLMODE:-disable}"

url_encode_env() {
    local var_name="$1"
    env SECRET_VAL="${!var_name:-}" "$PY_CMD" -c \
        'import os, urllib.parse; print(urllib.parse.quote(os.environ.get("SECRET_VAL", ""), safe=""))'
}

# 3) Python renderer:
#    - Preserves ${admin_ip}, ${dbsu}, ${repl}, ${monitor}, ${admin} for Pigsty runtime resolution.
#    - Resolves ${VAR:-default} deterministically in all modes.
#    - In development mode, leaves secret placeholders as explicit ${VAR} references
#      so git-tracked infra/pigsty.yml stays 100% deterministic and secret-free.
#    - In non-development modes, fails closed on any unresolved ${VAR}.
render_template() {
    local src="$1" dst="$2" mode="$3"
    if command -v cygpath >/dev/null 2>&1; then
        src="$(cygpath -w "$src")"
        dst="$(cygpath -w "$dst")"
    fi
    "$PY_CMD" - "$src" "$dst" "$mode" <<'PYEOF'
import os, re, sys

src, dst, mode = sys.argv[1], sys.argv[2], sys.argv[3]
preserve = {"admin_ip", "dbsu", "repl", "monitor", "admin"}
pat = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}")

missing = []
def repl(m):
    name, default = m.group(1), m.group(2)
    if name in preserve:
        return m.group(0)
    if default is not None:
        return os.environ.get(name) or default
    if mode == "development":
        # Keep secret placeholders deterministic and secret-free in dev output
        return m.group(0)
    if name in os.environ and os.environ[name] != "":
        return os.environ[name]
    missing.append(name)
    return m.group(0)

text = open(src, encoding="utf-8").read()
out = pat.sub(repl, text)
if missing:
    uniq = ", ".join(sorted(set(missing)))
    sys.exit(f"ERROR: Unresolved variables in {src} ({mode}): {uniq}")
with open(dst, "w", encoding="utf-8", newline="\n") as fh:
    fh.write(out)
PYEOF
    chmod 600 "$dst" 2>/dev/null || true
}

PIGSTY_TPL="$PROJECT_DIR/infra/pigsty.yml.tpl"
[ -f "$PIGSTY_TPL" ] || { echo "ERROR: Missing $PIGSTY_TPL" >&2; exit 1; }
render_template "$PIGSTY_TPL" "$RENDER_DIR/pigsty.yml" "$ENV"

# Render APISIX standalone YAML if template exists and not development check
APISIX_TPL="$PROJECT_DIR/gateway/apisix/apisix.yaml.tpl"
if [ -f "$APISIX_TPL" ] && [ "$ENV" != "development" ]; then
    render_template "$APISIX_TPL" "$RENDER_DIR/apisix.yaml" "$ENV"
fi

# Generate 0600 tmpfs env files for 3-plane PostgREST + Logto in OpenBao mode
if $USE_OPENBAO; then
    for plane in public admin service; do
        PF="$RENDER_DIR/postgrest-${plane}.env"
        PLANE_UPPER=$(printf '%s' "$plane" | tr '[:lower:]' '[:upper:]')
        pass_var="AUTH_${PLANE_UPPER}_PASS"
        aud_var="${PLANE_UPPER}_API_RESOURCE"
        schemas_var="PGRST_${PLANE_UPPER}_SCHEMAS"
        pool_var="PGRST_${PLANE_UPPER}_POOL"
        pass_enc="$(url_encode_env "$pass_var")"
        {
            printf 'PGRST_DB_URI=postgres://authenticator_%s:%s@%s:%s/%s?sslmode=%s&application_name=pgrst_%s\n' \
                "$plane" "$pass_enc" "${DB_HOST:-host.docker.internal}" "${PG_PORT:-5432}" "${DB_NAME:-app_db}" "$PG_SSLMODE" "$plane"
            printf 'PGRST_JWT_SECRET=%s\n' "${JWKS_JSON:-}"
            printf 'PGRST_JWT_AUD=%s\n' "${!aud_var:-}"
            printf 'PGRST_JWT_ROLE_CLAIM_KEY=$.pg_role\n'
            printf 'PGRST_DB_COUNT_ALLOWED=exact,estimated\n'
            printf 'PGRST_DB_SCHEMAS=%s\n' "${!schemas_var:-api_v1_platform}"
            printf 'PGRST_DB_POOL=%s\n' "${!pool_var:-10}"
        } > "$PF"
        chmod 600 "$PF"
    done
    LF="$RENDER_DIR/logto.env"
    logto_pass_enc="$(url_encode_env "LOGTO_DB_PASSWORD")"
    {
        printf 'DB_URL=postgres://logto:%s@%s:%s/%s?sslmode=%s\n' \
            "$logto_pass_enc" "${DB_HOST:-host.docker.internal}" "${LOGTO_DB_PORT:-5432}" "${DB_NAME:-app_db}" "$PG_SSLMODE"
        printf 'ENDPOINT=%s\n' "${LOGTO_ENDPOINT:-}"
        printf 'ADMIN_ENDPOINT=%s\n' "${LOGTO_ADMIN_ENDPOINT:-}"
    } > "$LF"
    chmod 600 "$LF"
fi

# Optional PgBouncer userlist validation (only if infra/userlist.txt exists)
USERLIST_SRC="$PROJECT_DIR/infra/userlist.txt"
if [ -f "$USERLIST_SRC" ]; then
    BAD_LINES=$(tr -d '\r' < "$USERLIST_SRC" \
        | grep -vE '^[[:space:]]*(#|--.*)?$' \
        | grep -cvE '^"[A-Za-z_][A-Za-z0-9_]*" "SCRAM-SHA-256\$[0-9]+:[A-Za-z0-9+/=]+\$[A-Za-z0-9+/=]+:[A-Za-z0-9+/=]+"$' || true)
    if [ "$BAD_LINES" -gt 0 ]; then
        echo "ERROR: $USERLIST_SRC contains $BAD_LINES invalid non-SCRAM lines" >&2
        exit 1
    fi
    cp "$USERLIST_SRC" "$RENDER_DIR/userlist.txt"
    chmod 600 "$RENDER_DIR/userlist.txt" 2>/dev/null || true
fi

echo "OK: render-config.sh ($ENV) -> $RENDER_DIR"
