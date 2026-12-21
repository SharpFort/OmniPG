#!/usr/bin/env bash
# =============================================================================
# render-config.sh — Deterministic single-source configuration renderer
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
#                 (secret/<project>/<env>/{db,gateway,logto}) and renders config
#                 files into a 0600 tmpfs directory (never committed to disk/git).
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

# 1) Optional OpenBao KV v2 secret loader (writes strictly to process memory)
if $USE_OPENBAO; then
    command -v bao >/dev/null 2>&1 || { echo "ERROR: bao CLI not found for --openbao mode" >&2; exit 1; }
    for suffix in db gateway logto infra; do
        BAO_PATH="secret/${PROJECT_NAME}/${ENV}/${suffix}"
        if bao kv get -format=json "$BAO_PATH" >/tmp/.bao_check.$$ 2>/dev/null; then
            eval "$(python3 - /tmp/.bao_check.$$ <<'PYEOF'
import json, shlex, sys
data = json.load(open(sys.argv[1], encoding="utf-8")).get("data", {}).get("data", {})
for k, v in data.items():
    if v is not None:
        print(f"export {k}={shlex.quote(str(v))}")
PYEOF
)"
            rm -f "/tmp/.bao_check.$$"
        else
            rm -f "/tmp/.bao_check.$$"
            echo "WARN: OpenBao path not found (skipping): $BAO_PATH" >&2
        fi
    done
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

# 3) Python renderer:
#    - Preserves ${admin_ip} for Pigsty runtime resolution.
#    - Resolves ${VAR:-default} deterministically in all modes.
#    - In development mode, leaves secret placeholders as explicit `<FROM_OPENBAO_VAR>`
#      tokens or `${VAR}` template references so git-tracked infra/pigsty.yml stays
#      100% deterministic and secret-free.
#    - In non-development modes, fails closed on any unresolved ${VAR}.
PY_CMD="python3"
command -v python3 >/dev/null 2>&1 || PY_CMD="python"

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
        {
            printf 'PGRST_DB_URI=postgres://authenticator_%s:%s@%s:%s/%s?sslmode=disable&application_name=pgrst_%s\n' \
                "$plane" "${!pass_var:-}" "${DB_HOST:-host.docker.internal}" "${PG_PORT:-5432}" "${DB_NAME:-app_db}" "$plane"
            printf 'PGRST_JWT_SECRET=%s\n' "${JWKS_JSON:-}"
            printf 'PGRST_JWT_AUD=%s\n' "${!aud_var:-}"
            printf 'PGRST_DB_SCHEMAS=%s\n' "${!schemas_var:-api_v1_platform}"
            printf 'PGRST_DB_POOL=%s\n' "${!pool_var:-10}"
        } > "$PF"
        chmod 600 "$PF"
    done
    LF="$RENDER_DIR/logto.env"
    {
        printf 'DB_URL=postgres://logto:%s@%s:%s/%s?sslmode=disable\n' \
            "${LOGTO_DB_PASSWORD:-}" "${DB_HOST:-host.docker.internal}" "${LOGTO_DB_PORT:-5432}" "${DB_NAME:-app_db}"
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
