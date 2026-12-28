# OpenBao Integration Guide (`OmniPG v1.2.0`)

This document describes the generic, project-agnostic OpenBao secrets lifecycle bundled with `OmniPG`:

```text
scripts/bao-bootstrap.sh  ->  scripts/render-config.sh <env> /run/<project> --openbao  ->  scripts/bao-raft-backup.sh --execute
```

No downstream application names, business key names, or static secrets belong in this repository. Downstream projects supply their own namespace (`PROJECT_NAME`), environment overlays, service-specific HCL policies, and Transit encryption key inventories.

---

## 1. End-to-End Lifecycle

### Step 1: Bootstrap Engines & Environment-Isolated Policies

Run once per environment (`dev`, `staging`, or `prod`) using an operator token exported strictly via environment variables (never passed on CLI argv):

```bash
export BAO_ADDR="https://127.0.0.1:8200"
export BAO_TOKEN="<operator-token>"

# Preview actions and HCL policies first
bash scripts/bao-bootstrap.sh prod --project myproj --with-backup-policy --dry-run

# Apply idempotently (safe to re-run)
bash scripts/bao-bootstrap.sh prod --project myproj --with-backup-policy
```

What `scripts/bao-bootstrap.sh` does:

- Validates `PROJECT_NAME`, `ENV` (`dev|staging|prod`), and mount names (`BAO_KV_MOUNT=secret`, `BAO_TRANSIT_MOUNT=transit`, optional `--enable-pki` with `BAO_PKI_MOUNT=pki`).
- Idempotently enables `kv-v2` and `transit` (plus optional `pki`), failing closed if an existing mount has an incompatible engine type.
- Does **not** dynamically enable audit devices (OpenBao v2.7.x — latest verified `v2.7.4` — configures declarative `audit/` in `/etc/openbao/openbao.hcl`).
- Writes environment-isolated least-privilege HCL policies:

| Policy Name | Scope | Intended Consumer |
| :--- | :--- | :--- |
| `<project>-<env>-deploy-ro` | `read` on `<kv>/data/<project>/<env>/{db,gateway,logto,infra}` and matching `metadata` + `list` | One-shot deploy / `render-config.sh --openbao` |
| `<project>-<env>-render-ro` | `read`/`list` on `<kv>/data\|metadata/<project>/<env>/*` plus `auth/token/lookup-self` (`read`) and `auth/token/renew-self` (`update`) | Runtime renderer using a periodic / renewable token (prevents `403` on self-renewal when created with `-no-default-policy`) |
| `<project>-<env>-raft-backup` (opt-in `--with-backup-policy`) | `read` on `sys/storage/raft/snapshot` plus `auth/token/lookup-self` (`read`) and `auth/token/renew-self` (`update`) | Cron / systemd timer running `scripts/bao-raft-backup.sh` |

> Create runtime periodic tokens without the default policy only when the attached policy explicitly includes `auth/token/lookup-self` and `auth/token/renew-self`.

---

### Step 2: Standard KV v2 Path Contract

`scripts/render-config.sh` loads the four core OmniPG paths by default and supports optional downstream extension paths via `EXTRA_BAO_PATHS` (space-separated):

| Path (`<kv_mount>/<project>/<env>/<category>`) | Loaded by Default | Typical Keys |
| :--- | :---: | :--- |
| `db` | Yes | `DB_PASSWORD`, `APP_MIGRATOR_PASSWORD`, `AUTH_PUBLIC_PASS`, `AUTH_ADMIN_PASS`, `AUTH_SERVICE_PASS`, `LOGTO_DB_PASSWORD` |
| `gateway` | Yes | `JWKS_JSON`, `LOGTO_WEBHOOK_SIGNING_KEY`, `WEBHOOK_INTERNAL_SECRET`, `PUBLIC_API_RESOURCE`, `ADMIN_API_RESOURCE`, `SERVICE_API_RESOURCE`, `OUTER_PROXY_CIDR`, `ADMIN_ALLOW_CIDR`, `SERVICE_ALLOW_CIDR` |
| `logto` | Yes | `LOGTO_ENDPOINT`, `LOGTO_ADMIN_ENDPOINT`, `LOGTO_EXTRA_FRAME_ANCESTOR` |
| `infra` | Yes | `PG_ADMIN_PASSWORD`, `PG_MONITOR_PASSWORD`, `PG_REPLICATION_PASSWORD`, `PATRONI_PASSWORD`, `HAPROXY_ADMIN_PASSWORD`, `ETCD_ROOT_PASSWORD`, `GRAFANA_ADMIN_PASSWORD`, `GRAFANA_VIEW_PASSWORD` |
| `integrations` (optional overlay) | Opt-in (`EXTRA_BAO_PATHS`) | External provider API keys, SMTP/SMS connector credentials |
| `storage` (optional overlay) | Opt-in (`EXTRA_BAO_PATHS`) | S3-compatible object storage credentials and bucket endpoints |

Render secrets strictly to a `0600` tmpfs directory (never commit rendered files to disk/git):

```bash
export PROJECT_NAME=myproj
export BAO_KV_MOUNT=secret
export PG_SSLMODE=verify-full            # required for cross-host PostgreSQL
export EXTRA_BAO_PATHS="storage"         # optional downstream overlay

bash scripts/render-config.sh production /run/myproj --openbao
```

`render-config.sh` percent-encodes database passwords when assembling `postgrest-{public,admin,service}.env` and `logto.env`, preserves `PG_SSLMODE`, and fails closed if any non-development template variable remains unresolved.

---

### Step 3: Scheduled Raft Snapshot Backup & Offsite Encryption

`scripts/bao-raft-backup.sh` defaults to `--dry-run`. Pass `--execute` for live backup execution in cron, systemd timers, or CI recovery jobs:

```bash
# Dry-run preview (default; zero side effects)
bash scripts/bao-raft-backup.sh --project myproj --env prod \
  --local-dir /var/backups/openbao --s3-uri s3://<backup-bucket>/openbao/prod

# Live encrypted backup to local directory + S3-compatible object storage
export BAO_ADDR="https://127.0.0.1:8200"
export BAO_TOKEN_FILE="/etc/openbao/backup.token"          # 0600, raft-backup policy
export SNAPSHOT_CIPHER_PASS_FILE="/etc/openbao/snap.pass"  # 0600, offline backup copy required
export S3_ENDPOINT_URL="https://<s3-compatible-endpoint>"
export AWS_ACCESS_KEY_ID="<key-id>"
export AWS_SECRET_ACCESS_KEY="<secret-key>"

bash scripts/bao-raft-backup.sh --execute --encrypt \
  --project myproj --env prod \
  --local-dir /var/backups/openbao \
  --s3-uri s3://<backup-bucket>/openbao/prod
```

Key properties:

- Unencrypted snapshots live only inside a `0700` `mktemp -d` workspace and are removed automatically via `trap EXIT`.
- Verifies snapshot non-empty size and `gzip -t` integrity before optional encryption.
- Encrypts via `openssl enc -aes-256-cbc -pbkdf2 -salt -pass env:SNAPSHOT_CIPHER_PASS` (passphrase never enters process argv).
- Emits a `.sha256` sidecar alongside every artifact and exits non-zero on any error (suitable for systemd timer `OnFailure=` or `vmalert` monitoring).
- Supports both `aws` CLI and env-only `rclone` (`--s3-tool auto|aws|rclone`).

---

## 2. Generic `vault://` and `transit://` Reference URI Protocol

Downstream configuration files (YAML/JSON overlays checked into git) should store **references**, never plaintext secret values:

### `vault://` (KV v2 Secret Reference)

```text
vault://<mount>/<project>/<env>/<category>#<field>
```

Examples:

- `vault://secret/myproj/prod/db#APP_MIGRATOR_PASSWORD`
- `vault://secret/myproj/prod/storage#S3_SECRET_ACCESS_KEY`
- `vault://secret/myproj/staging/integrations#SMTP_PASSWORD`

Consumer contract:

1. Validate scheme strictly against an explicit allowlist (`vault://`, `transit://`, optional `env://` for local dev only).
2. Enforce a prefix allowlist scoped to the consumer's own mount, project, and environment (for example `secret/<project>/<env>/`).
3. Reject path traversal (`..`), empty segments, unknown mount names, and unexpected query strings.
4. Resolve `<mount>/<path>` via KV v2 read API (`/v1/<mount>/data/<path>`) and extract `<field>` from `data.data`.
5. Keep resolved secrets in memory only; never log or echo resolved values.

### `transit://` (Transit Engine Key Reference)

```text
transit://<mount>/keys/<key-name>
```

Examples:

- `transit://transit/keys/app-envelope-key`
- `transit://transit/keys/app-hmac-index-key`

Consumer contract:

1. Enforce an explicit per-service allowlist of permitted key names (never accept arbitrary caller-supplied key paths).
2. Grant the service policy only the exact verbs required (`update` on `<mount>/encrypt/<key>`, `<mount>/decrypt/<key>`, or `<mount>/hmac/<key>`).
3. Treat Transit key material as non-exportable; rotate versions via `bao write -f <mount>/keys/<key>/rotate` and support versioned ciphertext prefixes (`vault:v1:...`).

### `env://` (Local Development Fallback)

```text
env://<ENV_VAR_NAME>
```

Only enable `env://` in non-production environments with an explicit prefix allowlist (reject unapproved variable names).

---

## 3. Operational Hardening Checklist

- Keep Shamir unseal shares (e.g., 5-of-3) and the Raft snapshot encryption passphrase backed up in at least two separate offline locations.
- Revoke the initial root token after bootstrapping scoped policies and periodic tokens.
- Run a periodic token renewal job against `/etc/openbao/render.token` (and `/etc/openbao/backup.token`) and alert if renewal fails or TTL drops below threshold.
- Periodically verify restore procedures in an isolated environment: decrypt with `openssl enc -d -aes-256-cbc -pbkdf2`, verify `.sha256`, and inspect/restore into a disposable OpenBao node.
- Keep all rendered runtime files on tmpfs (`/run/<project>/`) with `0600` permissions (or `0640` group-restricted where a container UID must read read-only config).
- Keep host Grafana on **`>= v13.4.1`** (fixes `CVE-2026-142621`, CVSS 9.2 CRITICAL) and set `[feature_toggles] sqlExpressions = false` in `grafana.ini` as defense-in-depth.
