#!/usr/bin/env bash
# =============================================================================
# bao-raft-backup.sh - OpenBao Raft snapshot export, encrypt, verify & upload
#
# Defaults to --dry-run for safety. Pass --execute for live snapshot runs.
#
# Usage:
#   bash scripts/bao-raft-backup.sh [options]
#
# Options:
#   --dry-run                   Preview steps without calling OpenBao (DEFAULT)
#   --execute                   Run snapshot save, verify, optional encrypt & upload
#   --project NAME              Project label for artifact naming (default: omnipg)
#   --env ENV                   Environment label: dev|staging|prod (default: prod)
#   --local-dir DIR             Copy final artifact (+ .sha256) to DIR atomically
#   --s3-uri URI                Upload final artifact (+ .sha256) to s3://bucket/prefix
#   --s3-tool TOOL              Upload backend: auto|aws|rclone (default: auto)
#   --encrypt                   Require AES-256-CBC PBKDF2 encryption
#   --no-encrypt                Skip local encryption (not recommended for remote storage)
#   --snapshot-only             Allow --execute with neither --local-dir nor --s3-uri
#   -h, --help                  Show this help text
#
# Environment variables (no secrets accepted on CLI argv):
#   BAO_ADDR                    OpenBao HTTPS endpoint (required for --execute)
#   BAO_TOKEN                   OpenBao token (or use BAO_TOKEN_FILE)
#   BAO_TOKEN_FILE              Path to 0600/0400 file containing OpenBao token
#   SNAPSHOT_CIPHER_PASS        Passphrase for openssl enc -aes-256-cbc -pbkdf2
#   SNAPSHOT_CIPHER_PASS_FILE   Path to 0600/0400 file containing cipher passphrase
#   S3_ENDPOINT_URL             Optional S3-compatible endpoint URL
#   AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY / AWS_DEFAULT_REGION (for aws/rclone)
#   RCLONE_S3_ENDPOINT / RCLONE_S3_ACCESS_KEY_ID / RCLONE_S3_SECRET_ACCESS_KEY
#
# Exit codes:
#   0  Success (or dry-run)
#   1  Runtime / OpenBao / verification / encryption / upload failure
#   2  Invalid arguments or missing required configuration
# =============================================================================
set -euo pipefail
umask 077

usage() {
    sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//'
}

MODE="dry-run"
PROJECT_NAME="${PROJECT_NAME:-omnipg}"
ENV_NAME="${BAO_ENV:-prod}"
LOCAL_DIR="${BACKUP_LOCAL_DIR:-}"
S3_URI="${BACKUP_S3_URI:-}"
S3_TOOL="${BACKUP_S3_TOOL:-auto}"
ENCRYPT_MODE="auto"
SNAPSHOT_ONLY="false"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run)
            MODE="dry-run"
            shift
            ;;
        --execute)
            MODE="execute"
            shift
            ;;
        --project)
            [ "$#" -ge 2 ] || { echo "ERROR: --project requires a value" >&2; exit 2; }
            PROJECT_NAME="$2"
            shift 2
            ;;
        --env)
            [ "$#" -ge 2 ] || { echo "ERROR: --env requires a value" >&2; exit 2; }
            ENV_NAME="$2"
            shift 2
            ;;
        --local-dir)
            [ "$#" -ge 2 ] || { echo "ERROR: --local-dir requires a value" >&2; exit 2; }
            LOCAL_DIR="$2"
            shift 2
            ;;
        --s3-uri)
            [ "$#" -ge 2 ] || { echo "ERROR: --s3-uri requires a value" >&2; exit 2; }
            S3_URI="$2"
            shift 2
            ;;
        --s3-tool)
            [ "$#" -ge 2 ] || { echo "ERROR: --s3-tool requires a value" >&2; exit 2; }
            S3_TOOL="$2"
            shift 2
            ;;
        --encrypt)
            ENCRYPT_MODE="yes"
            shift
            ;;
        --no-encrypt)
            ENCRYPT_MODE="no"
            shift
            ;;
        --snapshot-only)
            SNAPSHOT_ONLY="true"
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

case "$ENV_NAME" in
    dev|staging|prod) ;;
    *)
        echo "ERROR: --env must be one of: dev, staging, prod (got: '${ENV_NAME}')" >&2
        exit 2
        ;;
esac

if [[ ! "$PROJECT_NAME" =~ ^[a-z][a-z0-9_-]{0,31}$ ]]; then
    echo "ERROR: Invalid project name: '${PROJECT_NAME}'" >&2
    exit 2
fi

case "$S3_TOOL" in
    auto|aws|rclone) ;;
    *)
        echo "ERROR: --s3-tool must be one of: auto, aws, rclone" >&2
        exit 2
        ;;
esac

if [ -n "$S3_URI" ] && [[ ! "$S3_URI" =~ ^s3://[A-Za-z0-9][A-Za-z0-9._-]*(/.*)?$ ]]; then
    echo "ERROR: --s3-uri must start with s3://<bucket>[/prefix]" >&2
    exit 2
fi

TIMESTAMP="$(date -u +%Y%m%dT%H%M%SZ)"
BASE_NAME="${PROJECT_NAME}-${ENV_NAME}-openbao-raft-${TIMESTAMP}.snap"

# Resolve encryption intent without echoing any passphrase
SHOULD_ENCRYPT="false"
if [ "$ENCRYPT_MODE" = "yes" ]; then
    SHOULD_ENCRYPT="true"
elif [ "$ENCRYPT_MODE" = "auto" ]; then
    if [ -n "${SNAPSHOT_CIPHER_PASS:-}" ] || [ -n "${SNAPSHOT_CIPHER_PASS_FILE:-}" ]; then
        SHOULD_ENCRYPT="true"
    fi
fi

EXT_SUFFIX=""
[ "$SHOULD_ENCRYPT" = "true" ] && EXT_SUFFIX=".enc"
ARTIFACT_NAME="${BASE_NAME}${EXT_SUFFIX}"

if [ "$MODE" = "dry-run" ]; then
    printf 'DRY_RUN: mode=dry-run project=%s env=%s artifact=%s encrypt=%s\n' \
        "$PROJECT_NAME" "$ENV_NAME" "$ARTIFACT_NAME" "$SHOULD_ENCRYPT"
    printf '  1. Save snapshot: bao operator raft snapshot save <tmp>/%s\n' "$BASE_NAME"
    printf '  2. Verify non-empty + gzip integrity check + SHA-256 checksum\n'
    if [ "$SHOULD_ENCRYPT" = "true" ]; then
        printf '  3. Encrypt locally: openssl enc -aes-256-cbc -pbkdf2 -salt (pass env only)\n'
    else
        printf '  3. Encryption: disabled (set SNAPSHOT_CIPHER_PASS or pass --encrypt)\n'
    fi
    if [ -n "$LOCAL_DIR" ]; then
        printf '  4. Local atomic copy: %s/%s (+ .sha256)\n' "${LOCAL_DIR%/}" "$ARTIFACT_NAME"
    else
        printf '  4. Local copy: skipped (--local-dir not set)\n'
    fi
    if [ -n "$S3_URI" ]; then
        printf '  5. Remote S3 upload (%s): %s/%s (+ .sha256)\n' "$S3_TOOL" "${S3_URI%/}" "$ARTIFACT_NAME"
    else
        printf '  5. Remote S3 upload: skipped (--s3-uri not set)\n'
    fi
    printf 'DRY_RUN: no snapshot created, no files written, no network calls made.\n'
    exit 0
fi

# --- Live --execute mode ---
if [ -z "$LOCAL_DIR" ] && [ -z "$S3_URI" ] && [ "$SNAPSHOT_ONLY" != "true" ]; then
    echo "ERROR: --execute requires --local-dir, --s3-uri, or explicit --snapshot-only" >&2
    exit 2
fi

command -v bao >/dev/null 2>&1 || { echo "ERROR: bao CLI not found in PATH" >&2; exit 1; }

if [ -z "${BAO_ADDR:-}" ]; then
    echo "ERROR: BAO_ADDR must be set for --execute" >&2
    exit 2
fi

if [ -z "${BAO_TOKEN:-}" ] && [ -n "${BAO_TOKEN_FILE:-}" ]; then
    if [ ! -r "$BAO_TOKEN_FILE" ]; then
        echo "ERROR: BAO_TOKEN_FILE is not readable: $BAO_TOKEN_FILE" >&2
        exit 2
    fi
    BAO_TOKEN="$(tr -d '\r\n' < "$BAO_TOKEN_FILE")"
fi

if [ -z "${BAO_TOKEN:-}" ]; then
    echo "ERROR: BAO_TOKEN or BAO_TOKEN_FILE is required for --execute" >&2
    exit 2
fi
export BAO_ADDR BAO_TOKEN

if [ "$SHOULD_ENCRYPT" = "true" ]; then
    command -v openssl >/dev/null 2>&1 || { echo "ERROR: openssl not found for encryption" >&2; exit 1; }
    if [ -z "${SNAPSHOT_CIPHER_PASS:-}" ] && [ -n "${SNAPSHOT_CIPHER_PASS_FILE:-}" ]; then
        if [ ! -r "$SNAPSHOT_CIPHER_PASS_FILE" ]; then
            echo "ERROR: SNAPSHOT_CIPHER_PASS_FILE is not readable: $SNAPSHOT_CIPHER_PASS_FILE" >&2
            exit 2
        fi
        SNAPSHOT_CIPHER_PASS="$(tr -d '\r\n' < "$SNAPSHOT_CIPHER_PASS_FILE")"
    fi
    if [ -z "${SNAPSHOT_CIPHER_PASS:-}" ]; then
        echo "ERROR: --encrypt requires SNAPSHOT_CIPHER_PASS or SNAPSHOT_CIPHER_PASS_FILE" >&2
        exit 2
    fi
    export SNAPSHOT_CIPHER_PASS
fi

compute_sha256() {
    local f="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$f" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$f" | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 -r "$f" | awk '{print $1}'
    else
        echo "ERROR: no SHA-256 tool found (sha256sum/shasum/openssl)" >&2
        return 1
    fi
}

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bao-raft-backup.XXXXXX")"
chmod 700 "$WORK_DIR"
cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

RAW_SNAP="${WORK_DIR}/${BASE_NAME}"
FINAL_FILE="$RAW_SNAP"

# 1) Save Raft snapshot
if ! bao operator raft snapshot save "$RAW_SNAP"; then
    echo "ERROR: bao operator raft snapshot save failed" >&2
    exit 1
fi

# 2) Verify non-empty and gzip integrity (OpenBao Raft snapshots are gzip-compressed tar)
if [ ! -s "$RAW_SNAP" ]; then
    echo "ERROR: snapshot file is missing or empty" >&2
    exit 1
fi
if command -v gzip >/dev/null 2>&1; then
    if ! gzip -t "$RAW_SNAP"; then
        echo "ERROR: snapshot failed gzip integrity check" >&2
        exit 1
    fi
fi

# 3) Optional AES-256-CBC PBKDF2 encryption (passphrase passed strictly via env)
if [ "$SHOULD_ENCRYPT" = "true" ]; then
    ENC_FILE="${WORK_DIR}/${ARTIFACT_NAME}"
    openssl enc -aes-256-cbc -pbkdf2 -salt \
        -pass env:SNAPSHOT_CIPHER_PASS \
        -in "$RAW_SNAP" -out "$ENC_FILE"
    rm -f "$RAW_SNAP"
    FINAL_FILE="$ENC_FILE"
fi

if [ ! -s "$FINAL_FILE" ]; then
    echo "ERROR: final backup artifact is missing or empty" >&2
    exit 1
fi

FILE_BYTES="$(wc -c < "$FINAL_FILE" | tr -d '[:space:]')"
FILE_SHA256="$(compute_sha256 "$FINAL_FILE")"
CHECKSUM_FILE="${WORK_DIR}/${ARTIFACT_NAME}.sha256"
printf '%s  %s\n' "$FILE_SHA256" "$ARTIFACT_NAME" > "$CHECKSUM_FILE"

# 4) Optional atomic local copy
LOCAL_COPIED="false"
if [ -n "$LOCAL_DIR" ]; then
    mkdir -p "$LOCAL_DIR"
    TMP_DST="${LOCAL_DIR%/}/.${ARTIFACT_NAME}.tmp.$$"
    FINAL_DST="${LOCAL_DIR%/}/${ARTIFACT_NAME}"
    cp "$FINAL_FILE" "$TMP_DST"
    chmod 600 "$TMP_DST"
    mv -f "$TMP_DST" "$FINAL_DST"
    cp "$CHECKSUM_FILE" "${FINAL_DST}.sha256"
    chmod 600 "${FINAL_DST}.sha256"
    LOCAL_COPIED="true"
fi

# 5) Optional S3-compatible upload (env-only credentials)
UPLOADED="false"
if [ -n "$S3_URI" ]; then
    DST_PREFIX="${S3_URI%/}"
    TOOL_CHOICE="$S3_TOOL"
    if [ "$TOOL_CHOICE" = "auto" ]; then
        if command -v aws >/dev/null 2>&1; then
            TOOL_CHOICE="aws"
        elif command -v rclone >/dev/null 2>&1; then
            TOOL_CHOICE="rclone"
        else
            echo "ERROR: neither aws nor rclone found for --s3-uri upload" >&2
            exit 1
        fi
    fi

    if [ "$TOOL_CHOICE" = "aws" ]; then
        command -v aws >/dev/null 2>&1 || { echo "ERROR: aws CLI not found" >&2; exit 1; }
        AWS_ARGS=()
        if [ -n "${S3_ENDPOINT_URL:-}" ]; then
            AWS_ARGS+=(--endpoint-url "$S3_ENDPOINT_URL")
        fi
        aws "${AWS_ARGS[@]}" s3 cp "$FINAL_FILE" "${DST_PREFIX}/${ARTIFACT_NAME}" --only-show-errors
        aws "${AWS_ARGS[@]}" s3 cp "$CHECKSUM_FILE" "${DST_PREFIX}/${ARTIFACT_NAME}.sha256" --only-show-errors
        UPLOADED="true"
    else
        command -v rclone >/dev/null 2>&1 || { echo "ERROR: rclone CLI not found" >&2; exit 1; }
        # Uses env-only S3 backend (":s3:<bucket>/<prefix>"); reads RCLONE_S3_* vars
        export RCLONE_S3_PROVIDER="${RCLONE_S3_PROVIDER:-Other}"
        export RCLONE_S3_ENV_AUTH="${RCLONE_S3_ENV_AUTH:-false}"
        if [ -n "${S3_ENDPOINT_URL:-}" ] && [ -z "${RCLONE_S3_ENDPOINT:-}" ]; then
            export RCLONE_S3_ENDPOINT="$S3_ENDPOINT_URL"
        fi
        BUCKET_PATH="${DST_PREFIX#s3://}"
        rclone copyto "$FINAL_FILE" ":s3:${BUCKET_PATH}/${ARTIFACT_NAME}"
        rclone copyto "$CHECKSUM_FILE" ":s3:${BUCKET_PATH}/${ARTIFACT_NAME}.sha256"
        UPLOADED="true"
    fi
fi

printf 'OK: raft_snapshot timestamp=%s artifact=%s bytes=%s sha256=%s encrypted=%s local_copied=%s uploaded=%s\n' \
    "$TIMESTAMP" "$ARTIFACT_NAME" "$FILE_BYTES" "$FILE_SHA256" "$SHOULD_ENCRYPT" "$LOCAL_COPIED" "$UPLOADED"
