# OmniPG

**OmniPG** = **"Omnipotent" + PostgreSQL**.

A self-contained, zero-backend database-driven application platform built on **PostgreSQL 19**, **Pigsty v4.7.0**, **OpenBao**, **Logto**, **APISIX Standalone**, and **3-plane PostgREST**.

---

## Core Architecture

| Component | Role |
| :--- | :--- |
| **PostgreSQL 19** | Core data engine (`pg_idkit`, `postgis`, `pg_cron`, `pgaudit` restricted mode, `safeupdate` per API session) |
| **Pigsty v4.7.0** | Single-source IaC (`infra/pigsty.yml.tpl`), Patroni HA, VictoriaMetrics/Logs/Traces, OpenBao integration |
| **PostgREST ×3 (v14.15)** | Three isolated trust planes (`public` / `admin` / `service`) connecting directly to PG with independent JWT `aud` & DB roles |
| **APISIX Standalone (3.17)** | Data-plane YAML gateway (no etcd, no Admin API, no Dashboard in production); rate-limit 429, CORS allowlist, HMAC webhook verification |
| **Logto (pinned build)** | Self-hosted OIDC/IAM with build-time `--strict` CSP/XFO patching; shares `app_db.public` with minimal `CREATEROLE` |
| **OpenBao** | KV v2 secrets, Transit encryption, PKI, dynamic database credentials (rendered to `0600` tmpfs) |

> Redis, Casdoor, and Syncer have been retired from the default single-node baseline.

## Repository Layout

```text
OmniPG/
├── db/              # Migrations, src (functions/triggers/privileges), api_v1 views/RPCs, pgTAP tests
├── gateway/         # docker-compose.yml (dev), docker-compose.prod.yml (3-plane prod), apisix/, logto/, postgrest/
├── infra/           # pigsty.yml.tpl (single source of truth), pigsty.yml (rendered), pgbouncer.ini, userlist.txt.tpl
├── scripts/         # render-config.sh, check-extensions.sh, apply-src.sh, verify-fresh-db.sh, deploy-*.sh
├── docs/            # Architecture, security review, and deployment documentation
└── .github/         # CI guards (env tracking ban, gitleaks, render diff, extensions, trivy, PG19/PG18) + hardened deploy workflows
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
