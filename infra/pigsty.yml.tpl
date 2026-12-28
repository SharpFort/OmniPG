# =============================================================================
# OmniPG Unified Pigsty Configuration (Single Source of Truth)
# Target: Pigsty v4.7.0 + PostgreSQL 19 (19.0) + Ubuntu 26.04 LTS
#
# Rendering:
#   - Development: bash scripts/render-config.sh development
#     Deterministically generates infra/pigsty.yml (CI asserts zero diff).
#   - Production:  bash scripts/render-config.sh production /run/${PROJECT_NAME:-omnipg} --openbao
#     Injects secrets from OpenBao KV v2 into a 0600 tmpfs directory.
#
# Security & Architecture Baseline (W0 A-4 + W1 verified findings + W3 10-role):
#   - Three-plane PostgREST connects directly to PG 5432 (no PgBouncer for PostgREST).
#   - Redis, vibe, and beta repos are DISABLED by default in single-node/prod.
#   - pg_default_hba_rules is cleared to remove Pigsty's default {addr: world} rule.
#   - Single-node with OpenBao: pin node_cluster explicitly on pg_meta so vault
#     does not override pg_id's `cls` label (W1 finding).
#   - OpenBao v2.7.4 configures declarative audit/ in /etc/openbao/openbao.hcl;
#     do NOT re-enable audit devices dynamically via API (W1 finding).
#   - Pigsty infra role may append 80/tcp to UFW; in pure-IP dev/private hosts
#     verify with `ufw status verbose` and remove 80/tcp if unintended (W1 finding).
#   - Docker daemon.json defaults to max-size: 100m with no max-file in Pigsty;
#     explicitly cap to max-size: 20m / max-file: 3 (W1 finding).
#   - Patroni DCS inherits oltp.yml defaults (max_connections=500,
#     auto_explain.log_analyze=on, track_functions=all); pin explicit overrides
#     below and verify with `patronictl show-config` after bootstrap (W1 finding).
# =============================================================================
all:
  children:
    pg-meta:
      hosts:
        127.0.0.1:
          pg_seq: 1
          pg_role: primary
      vars:
        pg_cluster: pg-meta
        # Keep node_cluster distinct from `vault` to prevent cls label override (W1)
        node_cluster: pg-meta
        # Production & governance extensions (§1.3).
        # Dev/CI/staging-only extensions (install explicitly where needed):
        #   pgtap, hypopg, index_advisor
        # Optional project extension slot: append via pg_extra_extensions in overrides.
        pg_extensions:
          - pgcrypto
          - pg_cron
          - postgis
          - pg_trgm
          - pg_idkit           # relocatable=false; pre-created in schema ext below
          - pg_stat_statements
          - auto_explain       # preloaded library only (no CREATE EXTENSION)
          - pgaudit            # allowed ONLY with restricted pgaudit.log (no all/read/write)
          - pg_repack
          - plpgsql_check
          - safeupdate         # installed ONLY; NEVER add to pg_libs (API sessions only)
          - pg_wait_sampling
          - pg_qualstats
          - pgstattuple
        pg_extra_extensions: []
        # Three-plane streamlined 10 roles + Platform IdP roles (Appendix B.2)
        # ORDER MATTERS: Define all NOLOGIN target roles FIRST, then LOGIN roles
        # that reference them via `roles: [...]` (prevents `role does not exist`).
        # Removed legacy roles: role_guest, editor, role_editor, viewer, role_super_admin
        pg_users:
          # --- 1) NOLOGIN target roles (define first) ---
          - name: app_owner
            nologin: true
            comment: "Owner of all business schemas, tables, views, and functions"
          - name: auditor
            nologin: true
            comment: "pgaudit.role target for object-level auditing"
          - name: web_anon
            nologin: true
            parameters:
              statement_timeout: "3s"
              jit: "off"
            comment: "Public anonymous role (read-only published data)"
          - name: role_member
            nologin: true
            parameters:
              statement_timeout: "5s"
              jit: "off"
            comment: "Authenticated end-user role (own rows & self-service)"
          - name: role_admin
            nologin: true
            parameters:
              statement_timeout: "30s"
              jit: "off"
            comment: "Admin plane operator role"
          - name: role_files_service
            nologin: true
            parameters:
              statement_timeout: "30s"
              jit: "off"
            comment: "Service plane role for media/file workers"
          - name: omnipg_logto_reader
            nologin: true
            bypassrls: true
            comment: "Owner of platform.* read-only projection views over public.* (BYPASSRLS)"
          - name: logto_locker
            nologin: true
            bypassrls: true
            comment: "Dedicated TOCTOU FOR KEY SHARE locker role for Logto membership checks"
          # --- 2) LOGIN roles referencing NOLOGIN targets above ---
          - name: authenticator_public
            login: true
            noinherit: true
            password: "${AUTH_PUBLIC_PASS}"
            roles: [web_anon, role_member]
            parameters:
              statement_timeout: "10s"
              idle_in_transaction_session_timeout: "30s"
              session_preload_libraries: "safeupdate"
              jit: "off"
            comment: "PostgREST-public auth role (C-end plane only)"
          - name: authenticator_admin
            login: true
            noinherit: true
            password: "${AUTH_ADMIN_PASS}"
            roles: [role_admin]
            parameters:
              statement_timeout: "30s"
              idle_in_transaction_session_timeout: "30s"
              session_preload_libraries: "safeupdate"
              jit: "off"
            comment: "PostgREST-admin auth role (Admin plane only)"
          - name: authenticator_service
            login: true
            noinherit: true
            password: "${AUTH_SERVICE_PASS}"
            roles: [role_files_service]
            parameters:
              statement_timeout: "30s"
              idle_in_transaction_session_timeout: "30s"
              session_preload_libraries: "safeupdate"
              jit: "off"
            comment: "PostgREST-service auth role (M2M service plane only)"
          - name: app_migrator
            login: true
            noinherit: true
            bypassrls: true
            password: "${APP_MIGRATOR_PASSWORD}"
            roles: [app_owner]
            parameters:
              lock_timeout: "10s"
              temp_file_limit: "20GB"
            comment: "Migrations and batch jobs (NO safeupdate; SET ROLE app_owner)"
          - name: logto
            login: true
            password: "${LOGTO_DB_PASSWORD}"
            privileges: [CREATEROLE]
            connlimit: 30
            comment: "Logto OIDC service account (shares app_db.public; CREATEROLE for tenant roles)"
        pg_databases:
          - name: app_db
            owner: app_owner
            comment: "OmniPG primary application database (Logto uses public schema)"
            schemas: [ext, platform, api_v1_platform]
            extensions:
              - { name: pgcrypto, schema: ext }
              - { name: postgis, schema: ext }
              - { name: pg_trgm, schema: ext }
              - { name: pg_idkit, schema: ext }
              - { name: pg_cron }
              - { name: pg_stat_statements }
              - { name: pgaudit, schema: ext }
              - { name: pg_repack }
              - { name: plpgsql_check, schema: ext }
              - { name: pg_wait_sampling, schema: ext }
              - { name: pg_qualstats, schema: ext }
              - { name: pgstattuple }
              # auto_explain & safeupdate do not use CREATE EXTENSION
        # Native Pigsty v4.7.0 HBA syntax (roles/pgsql/templates/pg_hba.conf):
        # Supports {user, db, addr, auth, title, order} OR {title, role, order, rules: [...]}.
        # Removes Pigsty's default {user: '${admin}', db: all, addr: world, auth: ssl} rule
        # while retaining all internal system rules (postgres/replicator/dbuser_monitor/dbuser_dba).
        pg_default_hba_rules:
          - { user: "${dbsu}", db: all, addr: local, auth: ident, title: "dbsu access via local os user ident", order: 100 }
          - { user: "${dbsu}", db: replication, addr: local, auth: ident, title: "dbsu replication from local os ident", order: 150 }
          - { user: "${repl}", db: replication, addr: localhost, auth: pwd, title: "replicator replication from localhost", order: 200 }
          - { user: "${repl}", db: replication, addr: intra, auth: pwd, title: "replicator replication from intranet", order: 250 }
          - { user: "${repl}", db: postgres, addr: intra, auth: pwd, title: "replicator postgres db from intranet", order: 300 }
          - { user: "${monitor}", db: all, addr: localhost, auth: pwd, title: "monitor from localhost with password", order: 350 }
          - { user: "${monitor}", db: all, addr: infra, auth: pwd, title: "monitor from infra host with password", order: 400 }
          - { user: "${admin}", db: all, addr: localhost, auth: pwd, title: "admin from localhost with password", order: 450 }
          - { user: "${admin}", db: all, addr: intra, auth: pwd, title: "admin from intranet nodes with password", order: 460 }
        pg_hba_rules:
          - { user: app_migrator, db: app_db, addr: localhost, auth: scram-sha-256, title: "controlled local migrations and batch jobs", order: 1000 }
          - { user: authenticator_public, db: app_db, addr: 172.20.0.11/32, auth: scram-sha-256, title: "PostgREST-public fixed container IP", order: 1010 }
          - { user: authenticator_admin, db: app_db, addr: 172.20.0.12/32, auth: scram-sha-256, title: "PostgREST-admin fixed container IP", order: 1020 }
          - { user: authenticator_service, db: app_db, addr: 172.20.0.13/32, auth: scram-sha-256, title: "PostgREST-service fixed container IP", order: 1030 }
          - { user: logto, db: app_db, addr: 172.20.0.9/32, auth: scram-sha-256, title: "Logto service account fixed container IP", order: 1040 }
          - { user: logto_tenant_app_db_default, db: app_db, addr: 172.20.0.9/32, auth: scram-sha-256, title: "Logto default tenant role fixed container IP", order: 1050 }
          - { user: logto_tenant_app_db_admin, db: app_db, addr: 172.20.0.9/32, auth: scram-sha-256, title: "Logto admin tenant role fixed container IP", order: 1060 }
          - title: "explicit reject all other IPv4 and IPv6"
            role: default
            order: 9999
            rules:
              - "host     all                all                0.0.0.0/0          reject"
              - "host     all                all                ::/0               reject"

    infra:
      hosts:
        127.0.0.1:
          infra_seq: 1
      vars:
        repo_enabled: false
        nginx_enabled: true
        grafana_enabled: true
        grafana_anon_enabled: false
        # Security advisory (CVE-2026-142621, CVSS 9.2 CRITICAL, fixed in 13.4.1):
        #   Ensure Grafana >= 13.4.1 and enforce defense-in-depth in /etc/grafana/grafana.ini:
        #     [feature_toggles]
        #     sqlExpressions = false
        # Host companion baseline (2026-12-28): PG 19.0, PostGIS 3.7.1, OpenBao v2.7.4,
        #   pgBackRest 2.60.2, PgBouncer 1.26.2, Patroni v5.0.0, lego v5.10.3,
        #   VictoriaMetrics v1.159.0, VictoriaLogs v1.57.0, VictoriaTraces v0.13.0,
        #   Vector v0.64.0, Alertmanager v0.35.1, cloudflared 2026.12.2.
        victoriametrics_enabled: true
        victorialogs_enabled: true
        victoriatraces_enabled: true
        dnsmasq_enabled: true
        chrony_enabled: true
        # ACME TLS: prefer lego v5+ with ECDSA P-384 (ec384)
        certbot_mode: lego
        lego_key_type: ec384

    etcd:
      hosts:
        127.0.0.1:
          etcd_seq: 1
      vars:
        etcd_cluster: etcd
        etcd_safeguard: true

    docker:
      hosts:
        127.0.0.1:
          docker_seq: 1
      vars:
        # Override Pigsty default 100m / unlimited files (W1 finding)
        docker_daemon_options:
          log-driver: json-file
          log-opts:
            max-size: "20m"
            max-file: "3"

    # Optional OpenBao (Pigsty v4.7 VAULT module, single-node or HA raft).
    # Uncomment and configure via OpenBao deployment playbook (./vault.yml -l vault).
    # Note: OpenBao v2.7.4 sets declarative audit/ in /etc/openbao/openbao.hcl (W1).
    # vault:
    #   hosts:
    #     127.0.0.1: { vault_seq: 1 }
    #   vars:
    #     vault_cluster: vault

  vars:
    version: v4.7.0
    admin_ip: "${admin_ip}"
    region: "${PIGSTY_REGION:-default}"
    node_timezone: "UTC"
    nodename_overwrite: false
    node_tune: oltp
    node_safeguard: true
    node_admin_ssh_exchange: false
    # Remove beta repository; keep stable node,infra,pgsql only
    node_repo_modules: "node,infra,pgsql"
    node_repo_remove: true
    node_etc_hosts:
      - "127.0.0.1 i.pigsty vault.pigsty"
    # Production default: [80, 443] (SSH restricted via cloud SG/VPN).
    # Pure-IP dev/private hosts may override to [22].
    # W1 finding: Pigsty infra role may append 80/tcp to UFW; verify after deploy.
    node_firewall_public_port: [80, 443]

    # PostgreSQL 19 baseline & security hardening
    pg_version: "${PG_VERSION:-19}"
    pg_locale: C.UTF-8
    pg_lc_collate: C.UTF-8
    pg_lc_ctype: C.UTF-8
    pg_conf: oltp.yml
    pg_checksum: true
    pg_safeguard: true
    pg_pwd_enc: scram-sha-256
    pg_packages: [pgsql-main, pgsql-common]
    # Hybrid post-quantum TLS groups (OpenSSL 3.5+ / PG19)
    pg_ssl_groups: "X25519MLKEM768:X25519:prime256v1:secp384r1"
    pg_sans: ["DNS:localhost", "DNS:pg-meta.internal", "IP:127.0.0.1"]

    # Shared preload libraries (NO safeupdate globally; API sessions only!)
    pg_libs: "pg_cron, pg_stat_statements, auto_explain, pgaudit, pg_wait_sampling, pg_qualstats"

    # Authoritative PG + Patroni DCS parameters (W0 A-4 + W1 verified alignment)
    pg_parameters:
      max_connections: 150
      shared_buffers: "3GB"
      effective_cache_size: "8GB"
      work_mem: "16MB"
      maintenance_work_mem: "512MB"
      random_page_cost: 1.1
      cron.database_name: app_db
      cron.timezone: "${CRON_TIMEZONE:-UTC}"
      compute_query_id: "on"
      track_io_timing: "on"
      track_functions: "pl"
      pg_stat_statements.track: "top"
      pg_stat_statements.max: 10000
      idle_in_transaction_session_timeout: "10min"
      log_lock_waits: "on"
      deadlock_timeout: "1s"
      log_temp_files: "64MB"
      log_statement: "ddl"
      log_connections: "on"
      log_disconnections: "on"
      log_min_duration_statement: "500ms"
      auto_explain.log_min_duration: "1s"
      auto_explain.log_analyze: "off"
      auto_explain.log_parameter_max_length: 0
      pgaudit.log: "ddl, role"
      pgaudit.log_parameter: "off"
      pgaudit.log_relation: "on"
      pgaudit.role: "auditor"

    # Explicitly disable vibe & redis modules by default
    vibe_enabled: false
    redis_enabled: false

    # Observability retention baseline (VictoriaMetrics / Logs / Traces)
    grafana_anon_enabled: false
    vmetrics_options: "-retentionPeriod=30d"
    vlogs_options: "-retentionPeriod=180d -retention.maxDiskSpaceUsageBytes=32GiB"
    vtraces_options: "-retentionPeriod=7d -retention.maxDiskSpaceUsageBytes=4GiB"

    # Infra portal (bound to internal/SSH tunnel; never expose anonymously)
    infra_portal:
      home: { domain: i.pigsty }
      grafana: { domain: g.pigsty, endpoint: "${admin_ip}:3000", websocket: true }
      vmetrics: { domain: p.pigsty, endpoint: "${admin_ip}:8428" }

    # Passwords injected from OpenBao KV v2 at render time (zero literals in repo)
    grafana_admin_password: "${GRAFANA_ADMIN_PASSWORD}"
    grafana_view_password: "${GRAFANA_VIEW_PASSWORD}"
    pg_admin_password: "${PG_ADMIN_PASSWORD}"
    pg_monitor_password: "${PG_MONITOR_PASSWORD}"
    pg_replication_password: "${PG_REPLICATION_PASSWORD}"
    patroni_password: "${PATRONI_PASSWORD}"
    haproxy_admin_password: "${HAPROXY_ADMIN_PASSWORD}"
    etcd_root_password: "${ETCD_ROOT_PASSWORD}"
