# OmniPG

**OmniPG** = **"Omnipotent" + PostgreSQL**.

A self-contained, zero-backend database-driven application platform built on **PostgreSQL 19**, **Pigsty v4.7.0**, **OpenBao (v2.7.4)**, **Logto (1.47.0)**, **APISIX Standalone (3.21.0-debian)**, and **3-plane PostgREST (v18.0)**.

---

## Core Architecture

| Component | Version (Pinned) | Role |
| :--- | :--- | :--- |
| **PostgreSQL** | `19.0` / `18.7` (CI matrix) | Core data engine (`pg_idkit`, `postgis` `3.7.1`, `pg_cron`, `pgaudit` restricted mode, `safeupdate` per API session) |
| **Pigsty** | `v4.7.0` | Single-source IaC (`infra/pigsty.yml.tpl`), Patroni `v5.0.0` HA, pgBouncer `1.26.2`, VictoriaMetrics/Logs/Traces, OpenBao integration |
| **PostgREST ×3** | `v18.0` (`@sha256:` pinned) | Three isolated trust planes (`public` / `admin` / `service`) connecting directly to PG with independent JWT `aud` & DB roles (`PGRST_JWT_ROLE_CLAIM_KEY="$.pg_role"`, `PGRST_DB_COUNT_ALLOWED="exact,estimated"`) |
| **APISIX Standalone** | `3.21.0-debian` (`@sha256:` pinned) | Data-plane YAML gateway in prod (no etcd, no Admin API, no Dashboard); rate-limit 429, CORS allowlist, HMAC webhook verification, `Prefer: count=exact` -> `estimated` rewrite |
| **Logto** | `1.47.0` (`@sha256:` pinned) | Self-hosted OIDC/IAM with build-time `--strict` CSP/XFO patching; shares `app_db.public` with minimal `CREATEROLE` |
| **OpenBao** | `v2.7.4` | KV v2 secrets, Transit encryption, PKI, dynamic database credentials (rendered to `0600` tmpfs) |
| **Dev-only Gateway Tools** | `etcd v3.6.18` / `Swagger UI v5.36.0` | Local development APISIX config store (`quay.io/coreos/etcd:v3.6.18`) and OpenAPI browser (`swaggerapi/swagger-ui:v5.36.0`), excluded from production |

> Redis, Casdoor, and Syncer have been retired from the default single-node baseline.

## Host Companion & Security Baseline (`v1.2.0`)

| Component | Recommended Version | Notes |
| :--- | :--- | :--- |
| **Grafana** | **`>= v13.4.1`** | **Security Critical**: Fixes `CVE-2026-142621` (CVSS 9.2 CRITICAL, SQL Expressions RCE); also configure `[feature_toggles] sqlExpressions = false` as defense-in-depth |
| **PostGIS** | `3.7.1` | Geospatial extension in `ext` schema |
| **pgBackRest** | `2.60.2` | Physical backup & PITR |
| **VictoriaMetrics / Logs / Traces** | `v1.159.0` / `v1.57.0` / `v0.13.0` | Metrics, logs, and traces observability stack |
| **Vector / Alertmanager** | `v0.64.0` / `v0.35.1` | Log shipping and alert routing |
| **cloudflared / lego** | `2026.12.2` / `v5.10.3` | Tunnel ingress and ACME ECDSA P-384 TLS certificates |
| **CI Security & Migration Tools** | `gitleaks 8.30.1` / `trivy 0.77.0` / `dbmate v2.39.0` | Pinned in `.github/workflows/ci.yml` |

## Repository Layout

```text
OmniPG/
├── db/              # Migrations, src (functions/triggers/privileges), api_v1 views/RPCs, pgTAP tests
├── gateway/         # docker-compose.yml (dev), docker-compose.prod.yml (3-plane prod), apisix/, logto/, postgrest/
├── infra/           # pigsty.yml.tpl (single source of truth), pigsty.yml (rendered), pgbouncer.ini, userlist.txt.tpl
├── scripts/         # render-config.sh, check-extensions.sh, apply-src.sh, verify-fresh-db.sh, deploy-*.sh
├── docs/            # Architecture, security review, and deployment documentation
└── .github/         # CI guards (env tracking ban, gitleaks, render diff, extensions, trivy, PostgREST v18+APISIX 3.21 smoke, PG19/PG18) + hardened deploy workflows
```

## Quick Start

```bash
# Clone the repository
git clone https://github.com/SharpFort/OmniPG.git
cd OmniPG

# Local dev environment (never commit .env files)
cp gateway/.env.example gateway/.env
bash scripts/render-config.sh development
bash scripts/check-extensions.sh

# Validate production 3-plane gateway stack
docker compose -f gateway/docker-compose.prod.yml config --quiet
```

## Documentation

- [Docs Index](./docs/)
- [Wiki](./wiki/)

## License

MIT
