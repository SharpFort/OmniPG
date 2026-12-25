#!/usr/bin/env bash
# =============================================================================
# bao-bootstrap.sh - Idempotent OpenBao base engine & policy bootstrapper
#
# Usage:
#   BAO_ADDR=https://127.0.0.1:8200 BAO_TOKEN=<token> \
#     bash scripts/bao-bootstrap.sh <dev|staging|prod> [options]
#
# Options:
#   --project NAME          Project namespace (env: PROJECT_NAME, default: omnipg)
#   --kv-mount MOUNT        KV v2 mount path (env: BAO_KV_MOUNT, default: secret)
#   --transit-mount MOUNT   Transit mount path (env: BAO_TRANSIT_MOUNT, default: transit)
#   --enable-pki            Idempotently enable PKI secrets engine (env: ENABLE_PKI=true)
#   --pki-mount MOUNT       PKI mount path (env: BAO_PKI_MOUNT, default: pki)
#   --with-backup-policy    Also write <project>-<env>-raft-backup policy
#   --dry-run               Print planned actions and HCL policies without calling OpenBao
#   -h, --help              Show this help text
#
# Notes:
#   - Authenticates strictly via BAO_ADDR and BAO_TOKEN environment variables.
#   - Never prints, logs, or accepts BAO_TOKEN as a CLI argument.
#   - Does NOT dynamically enable audit devices (OpenBao v2.7+ uses declarative
#     audit/ configuration in /etc/openbao/openbao.hcl).
#   - Writes environment-isolated policies:
#       <project>-<env>-deploy-ro : read core {db,gateway,logto,infra} KV v2 paths
#       <project>-<env>-render-ro : read env subtree + auth/token/{lookup,renew}-self
#                                   for safe periodic token self-renewal
# =============================================================================
set -euo pipefail

usage() {
    sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'
}

PROJECT_NAME="${PROJECT_NAME:-omnipg}"
ENV_NAME="${BAO_ENV:-}"
KV_MOUNT="${BAO_KV_MOUNT:-secret}"
TRANSIT_MOUNT="${BAO_TRANSIT_MOUNT:-transit}"
ENABLE_PKI="${ENABLE_PKI:-false}"
PKI_MOUNT="${BAO_PKI_MOUNT:-pki}"
WITH_BACKUP_POLICY="${WITH_BACKUP_POLICY:-false}"
DRY_RUN="${DRY_RUN:-false}"

while [ "$#" -gt 0 ]; do
    case "$1" in
        dev|staging|prod)
            if [ -n "$ENV_NAME" ]; then
                echo "ERROR: Environment specified more than once: $1" >&2
                exit 2
            fi
            ENV_NAME="$1"
            shift
            ;;
        --project)
            [ "$#" -ge 2 ] || { echo "ERROR: --project requires a value" >&2; exit 2; }
            PROJECT_NAME="$2"
            shift 2
            ;;
        --kv-mount)
            [ "$#" -ge 2 ] || { echo "ERROR: --kv-mount requires a value" >&2; exit 2; }
            KV_MOUNT="$2"
            shift 2
            ;;
        --transit-mount)
            [ "$#" -ge 2 ] || { echo "ERROR: --transit-mount requires a value" >&2; exit 2; }
            TRANSIT_MOUNT="$2"
            shift 2
            ;;
        --enable-pki)
            ENABLE_PKI="true"
            shift
            ;;
        --pki-mount)
            [ "$#" -ge 2 ] || { echo "ERROR: --pki-mount requires a value" >&2; exit 2; }
            PKI_MOUNT="$2"
            shift 2
            ;;
        --with-backup-policy)
            WITH_BACKUP_POLICY="true"
            shift
            ;;
        --dry-run)
            DRY_RUN="true"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

# Validate inputs strictly
case "$ENV_NAME" in
    dev|staging|prod) ;;
    *)
        echo "ERROR: ENV must be one of: dev, staging, prod (got: '${ENV_NAME}')" >&2
        exit 2
        ;;
esac

validate_ident() {
    local label="$1" val="$2"
    if [[ ! "$val" =~ ^[a-z][a-z0-9_-]{0,31}$ ]]; then
        echo "ERROR: Invalid ${label}: '${val}' (must match ^[a-z][a-z0-9_-]{0,31}$)" >&2
        exit 2
    fi
}

validate_ident "PROJECT_NAME" "$PROJECT_NAME"
validate_ident "BAO_KV_MOUNT" "$KV_MOUNT"
validate_ident "BAO_TRANSIT_MOUNT" "$TRANSIT_MOUNT"
validate_ident "BAO_PKI_MOUNT" "$PKI_MOUNT"

PY_CMD="python3"
command -v python3 >/dev/null 2>&1 || PY_CMD="python"

DEPLOY_POLICY="${PROJECT_NAME}-${ENV_NAME}-deploy-ro"
RENDER_POLICY="${PROJECT_NAME}-${ENV_NAME}-render-ro"
BACKUP_POLICY="${PROJECT_NAME}-${ENV_NAME}-raft-backup"

emit_deploy_ro_hcl() {
    cat <<EOF
# Managed by OmniPG scripts/bao-bootstrap.sh
# Environment-isolated read-only policy for render-config.sh --openbao
path "${KV_MOUNT}/data/${PROJECT_NAME}/${ENV_NAME}/db" {
  capabilities = ["read"]
}
path "${KV_MOUNT}/data/${PROJECT_NAME}/${ENV_NAME}/gateway" {
  capabilities = ["read"]
}
path "${KV_MOUNT}/data/${PROJECT_NAME}/${ENV_NAME}/logto" {
  capabilities = ["read"]
}
path "${KV_MOUNT}/data/${PROJECT_NAME}/${ENV_NAME}/infra" {
  capabilities = ["read"]
}
path "${KV_MOUNT}/metadata/${PROJECT_NAME}/${ENV_NAME}/db" {
  capabilities = ["read"]
}
path "${KV_MOUNT}/metadata/${PROJECT_NAME}/${ENV_NAME}/gateway" {
  capabilities = ["read"]
}
path "${KV_MOUNT}/metadata/${PROJECT_NAME}/${ENV_NAME}/logto" {
  capabilities = ["read"]
}
path "${KV_MOUNT}/metadata/${PROJECT_NAME}/${ENV_NAME}/infra" {
  capabilities = ["read"]
}
path "${KV_MOUNT}/metadata/${PROJECT_NAME}/${ENV_NAME}/" {
  capabilities = ["list"]
}
EOF
}

emit_render_ro_hcl() {
    cat <<EOF
# Managed by OmniPG scripts/bao-bootstrap.sh
# Runtime render policy supporting periodic token self-inspection and renewal
path "${KV_MOUNT}/data/${PROJECT_NAME}/${ENV_NAME}/*" {
  capabilities = ["read"]
}
path "${KV_MOUNT}/metadata/${PROJECT_NAME}/${ENV_NAME}/*" {
  capabilities = ["read", "list"]
}
path "auth/token/lookup-self" {
  capabilities = ["read"]
}
path "auth/token/renew-self" {
  capabilities = ["update"]
}
EOF
}

emit_backup_hcl() {
    cat <<EOF
# Managed by OmniPG scripts/bao-bootstrap.sh
# Minimal Raft snapshot backup policy (cron / systemd timer)
path "sys/storage/raft/snapshot" {
  capabilities = ["read"]
}
path "auth/token/lookup-self" {
  capabilities = ["read"]
}
path "auth/token/renew-self" {
  capabilities = ["update"]
}
EOF
}

if [ "$DRY_RUN" = "true" ]; then
    printf 'DRY_RUN: project=%s env=%s kv_mount=%s transit_mount=%s enable_pki=%s pki_mount=%s with_backup_policy=%s\n' \
        "$PROJECT_NAME" "$ENV_NAME" "$KV_MOUNT" "$TRANSIT_MOUNT" "$ENABLE_PKI" "$PKI_MOUNT" "$WITH_BACKUP_POLICY"
    printf -- '--- plan: enable secrets engines (idempotent) ---\n'
    printf '  kv-v2   -> %s/\n' "$KV_MOUNT"
    printf '  transit -> %s/\n' "$TRANSIT_MOUNT"
    if [ "$ENABLE_PKI" = "true" ]; then
        printf '  pki     -> %s/\n' "$PKI_MOUNT"
    fi
    printf -- '--- policy: %s ---\n' "$DEPLOY_POLICY"
    emit_deploy_ro_hcl
    printf -- '--- policy: %s ---\n' "$RENDER_POLICY"
    emit_render_ro_hcl
    if [ "$WITH_BACKUP_POLICY" = "true" ]; then
        printf -- '--- policy: %s ---\n' "$BACKUP_POLICY"
        emit_backup_hcl
    fi
    exit 0
fi

# Live mode preconditions (fail closed, zero secret echoing)
command -v bao >/dev/null 2>&1 || { echo "ERROR: bao CLI not found in PATH" >&2; exit 1; }
command -v "$PY_CMD" >/dev/null 2>&1 || { echo "ERROR: python3/python not found in PATH" >&2; exit 1; }
if [ -z "${BAO_ADDR:-}" ]; then
    echo "ERROR: BAO_ADDR must be set in environment" >&2
    exit 1
fi
if [ -z "${BAO_TOKEN:-}" ]; then
    echo "ERROR: BAO_TOKEN must be set in environment (never passed via CLI args)" >&2
    exit 1
fi
export BAO_ADDR BAO_TOKEN

# Verify OpenBao connectivity without printing token or sensitive responses
bao status >/dev/null 2>&1 || {
    echo "ERROR: OpenBao is unreachable or sealed at BAO_ADDR=${BAO_ADDR}" >&2
    exit 1
}

MOUNTS_JSON="$(bao secrets list -format=json)"

ensure_engine() {
    local mount="$1" engine_type="$2"
    local state
    state="$(MOUNTS_JSON="$MOUNTS_JSON" "$PY_CMD" - "$mount" "$engine_type" <<'PYEOF'
import json, os, sys
mount, expected_type = sys.argv[1].rstrip("/") + "/", sys.argv[2]
mounts = json.loads(os.environ["MOUNTS_JSON"])
entry = mounts.get(mount)
if entry is None:
    print("missing")
else:
    actual = entry.get("type", "")
    opts = entry.get("options") or {}
    ver = str(opts.get("version", ""))
    if expected_type == "kv-v2":
        if actual == "kv" and ver == "2":
            print("ok")
        else:
            print(f"mismatch:{actual}:v{ver}")
    elif actual == expected_type:
        print("ok")
    else:
        print(f"mismatch:{actual}")
PYEOF
)"
    case "$state" in
        ok)
            printf 'OK: secrets engine already enabled: %s/ (%s)\n' "$mount" "$engine_type"
            ;;
        missing)
            if [ "$engine_type" = "kv-v2" ]; then
                bao secrets enable -path="$mount" -version=2 kv >/dev/null
            else
                bao secrets enable -path="$mount" "$engine_type" >/dev/null
            fi
            printf 'OK: enabled secrets engine: %s/ (%s)\n' "$mount" "$engine_type"
            ;;
        *)
            printf 'ERROR: mount %s/ exists with incompatible engine (%s; expected %s)\n' \
                "$mount" "$state" "$engine_type" >&2
            exit 1
            ;;
    esac
}

ensure_engine "$KV_MOUNT" "kv-v2"
ensure_engine "$TRANSIT_MOUNT" "transit"
if [ "$ENABLE_PKI" = "true" ]; then
    ensure_engine "$PKI_MOUNT" "pki"
fi

emit_deploy_ro_hcl | bao policy write "$DEPLOY_POLICY" - >/dev/null
printf 'OK: policy written: %s\n' "$DEPLOY_POLICY"

emit_render_ro_hcl | bao policy write "$RENDER_POLICY" - >/dev/null
printf 'OK: policy written: %s\n' "$RENDER_POLICY"

if [ "$WITH_BACKUP_POLICY" = "true" ]; then
    emit_backup_hcl | bao policy write "$BACKUP_POLICY" - >/dev/null
    printf 'OK: policy written: %s\n' "$BACKUP_POLICY"
fi

printf 'OK: bao-bootstrap complete (project=%s env=%s)\n' "$PROJECT_NAME" "$ENV_NAME"
