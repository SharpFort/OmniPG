# W5 阶段上游基座收口与三平面生产栈重构验收报告（w5-omnipg-overhaul-evidence.md）

> **执行日期**：2026-12-21（CST）
> **工作分支**：`feat/pg19-pigsty47-3plane`（基于 `origin/main` @ `24e58a8`；**暂未合并回 `main`、暂未打 `v1.0.0` Tag、未修改下游业务仓或子模块指针**）
> **脱敏与公开仓红线声明**：本报告及本分支全部新增/修改代码不包含任何真实密码、API Key、Webhook Secret、Token、私钥、真实公网 IP，也不包含任何下游私有业务仓名称。

---

## 1. W5 DoD 自检表（8 / 8）

| # | 验收项 | 实跑结果摘要 | 判定 |
| ---: | :--- | :--- | :---: |
| 1 | 分支与工作区干净（`feat/pg19-pigsty47-3plane`） | `branch --show-current == feat/pg19-pigsty47-3plane`；提交报告后 `git status --short` 为空 | PASS |
| 2 | 下游业务仓与子模块零修改 | 主仓与 `platform/omnipg` 子模块 `git status --short` 均为空 | PASS |
| 3 | `git ls-files '*env*'` 仅保留示例模板 | 仅输出 `.env.example` 与 `gateway/.env.example`（已 `git rm` `.env.{development,staging,production}`） | PASS |
| 4 | 新改动零业务字样、零明文密钥、零 `:latest`、零 `StrictHostKeyChecking=no` | `git diff origin/main` 新增行命中 0 处私有业务名、0 处 `StrictHostKeyChecking=no`、0 处 `:latest`（仅 `gateway/docker-compose.prod.yml` 与 `gateway/docker-compose.yml` 全钉 `@sha256:`） | PASS |
| 5 | `scripts/render-config.sh development` 零 diff | `diff -u infra/pigsty.yml /tmp/omnipg-w5-render2/pigsty.yml` → **0 行差异**（`RENDER_ZERO_DIFF=OK`） | PASS |
| 6 | `scripts/check-extensions.sh` 正反双验 | 正例放行 14 项扩展（含受限 `pgaudit`、`pg_idkit` `schema: ext`、`safeupdate` 仅装包不进 `pg_libs`）；8 项反例（`pgaudit.log={all,read,write}`、`pgsodium`、`pg_net`、`pg_graphql`、`safeupdate` 入 `pg_libs`、`pg_idkit` 缺 `schema: ext`）全部 `rc=1` 阻断 | PASS |
| 7 | 三平面生产网关校验（Compose / G-11 / Logto `--strict` / Trivy） | `docker compose -f gateway/docker-compose.prod.yml config --quiet` PASS；3 个 PostgREST `--dump-config` G-11 全键生效 PASS；Logto `--strict` 构建命中 `cspHit=1, frameguardHit=1` 且空 origin 阻断 PASS；`trivy config gateway/` `logto/Dockerfile` **0 HIGH / 0 CRITICAL** | PASS |
| 8 | 远端 PG19 隔离库 `w5_omnipg_test` 冷建与平台视图权限验收 | `MIGRATIONS_SUMMARY: ok=14 warn=0`、`VIEWS_APPLY_SUMMARY: ok=33 fail=0`、`VIEWS_TOTAL=31 INVOKER_TRUE=31 MISSING=0`、`PUB_FUNC=0 PUB_VIEW=0 GUEST_VIEW=0 ANON_VIEW=0`、`MEMBER_SENSITIVE_SELECT=0 ADMIN_VIEW_SELECT=31`、`CLUSTER_ROLES_UNCHANGED=OK`、`CLEANUP_DONE=OK` | PASS |

---

## 2. 分步 Commit 清单

| 阶段 | Commit SHA | Commit Message | 文件数 / 变更概要 |
| :--- | :--- | :--- | :--- |
| **Step 5.1** | `4e46ef1` | `security(env): untrack .env.* files, enforce OpenBao path contract and CI secret guards` | 9 文件（`+189 / -360`）：删除 `.env.{development,staging,production}`；重写 `.env.example` 与 `gateway/.env.example`（OpenBao KV v2 路径契约）；脱敏 `docs/审查文档/20-*.md`、`gateway/postgrest/postgrest.conf`、`scripts/verify-fresh-db.sh`；`.github/workflows/ci.yml` 增加 `.env*` 禁追与 Gitleaks |
| **Step 5.2** | `27ccdc6` | `feat(infra): unify Pigsty v4.7 + PG19 single-source template, 10-role isolation and extension guards` | 19 文件（`+1083 / -1865`）：删除 `infra/postgresql.conf`、`infra/redis.conf`；清理 Casdoor/Syncer 残留与 `db/schema.sql` 废弃扩展；新增 `078_dedup_tenant_org_indexes.sql` 消除 5 对重复索引；重构 `infra/pigsty.yml.tpl`、`infra/pigsty.phase2.example.yml`、`scripts/render-config.sh`（支持 `--openbao` 至 `0600` tmpfs）、`scripts/check-extensions.sh` 及 `deploy-infra/start/stop.sh` |
| **Step 5.3** | `a3194d4` | `feat(gateway): add prod 3-plane PostgREST, APISIX standalone YAML and build-time pinned Logto` | 8 文件（`+634 / -89`）：新增 `gateway/docker-compose.prod.yml`、`gateway/apisix/config.prod.yaml`、`gateway/apisix/apisix.yaml.tpl`、`gateway/logto/Dockerfile`；升级 `logto-csp-patch.js --strict`；加固开发态 `gateway/docker-compose.yml`（全端口 `127.0.0.1:` 绑定、去失效变量、去 `:latest`） |
| **Step 5.4** | `c1684c2` | `fix(platform,ci): enforce security_invoker platform views and harden deploy workflows` | 32 文件（`+450 / -438`）：全部 31 个 `api_v1_platform` 视图补齐 `security_invoker = true`；收紧 `99_revoke_public.sql` 与 `zz_grant_all.sql`；`init-logto-reader.sh` 补 `WITH GRANT OPTION`；重写 4 个 `deploy-*.yml`（`StrictHostKeyChecking=yes` + `SSH_KNOWN_HOSTS` + OpenBao 目标机渲染 + `environment: production`）；升级 `ci.yml`（零 diff / 扩展策略 / Compose / Trivy / PG19+PG18 矩阵） |

---

## 3. 关键验证证据摘要

### 3.1 固定镜像 Digest 清单（零 `:latest`）

| 组件 | 固定镜像引用（Tag + 官方 manifest `@sha256`） |
| :--- | :--- |
| **PostgREST ×3** (`public`/`admin`/`service`) | `postgrest/postgrest:v14.15@sha256:2f8e7b656f09db697a8875177694b417b35cb76c21370de07fc54e711e902326` |
| **APISIX Standalone** | `apache/apisix:3.17.0-debian@sha256:0e5377839f4ff5e322a5686ab6ce6797ba768008aca1bfc9b71149c3b326c4df` |
| **Logto Base** (`gateway/logto/Dockerfile`) | `ghcr.io/logto-io/logto:1.47.0@sha256:178f43826ac7fca253e1bb730ad6b18a969bec17894fd462ad655f8de4cd8bbf` |

### 3.2 `postgrest --dump-config` 三平面 G-11 实测对照

| 配置键 | `postgrest-public` | `postgrest-admin` | `postgrest-service` |
| :--- | :--- | :--- | :--- |
| `db-uri` (脱敏) | `authenticator_public@5432/app_db` (`pgrst_public`) | `authenticator_admin@5432/app_db` (`pgrst_admin`) | `authenticator_service@5432/app_db` (`pgrst_service`) |
| `db-anon-role` | `"web_anon"` | `""`（禁匿名） | `""`（禁匿名） |
| `db-extra-search-path` | `"ext"` | `"ext"` | `"ext"` |
| `db-pool` | `20` | `10` | `10` |
| `db-prepared-statements` | `true` | `true` | `true` |
| `db-channel-enabled` / `db-channel` | `true` / `"pgrst"` | `true` / `"pgrst"` | `true` / `"pgrst"` |
| `jwt-aud` | `"https://api.example.com"` | `"https://admin-api.example.com"` | `"https://svc-api.example.com"` |
| `db-max-rows` | `1000` | `1000` | `1000` |
| `db-aggregates-enabled` | `false` | `false` | `false` |
| `openapi-mode` | `"disabled"` | `"disabled"` | `"disabled"` |
| `admin-server-port` | `3001` | `3001` | `3001` |
| `server-timing-enabled` | `true` | `true` | `true` |
| `server-trace-header` | `"traceparent"` | `"traceparent"` | `"traceparent"` |
| `log-level` | `"warn"` | `"warn"` | `"warn"` |

> 已彻底移除失效环境变量：`PGRST_CORS_ORIGINS`、`PGRST_MAX_ROWS`、`PGRST_PRE_ERROR_EXTENDED`、`PGRST_DB_MAX_PREPARED_STATEMENTS`。

### 3.3 Logto 构建期 `--strict` 补丁与 Trivy 扫描

- **正例构建**（`docker build --no-cache -t omnipg/logto:1.47.0-patched -f gateway/logto/Dockerfile gateway/`）：
  ```text
  [logto-csp-patch] main-SQVA3QNM.js: patched frame-ancestors += https://admin.example.com
  [logto-csp-patch] main-SQVA3QNM.js: patched basic frameguard disabled
  [logto-csp-patch] OK: files=1, modified=1, cspHit=1, frameguardHit=1, strict=true
  ```
- **负例阻断**（`LOGTO_EXTRA_FRAME_ANCESTOR='' node /p/logto-csp-patch.js --strict`）：
  ```text
  [logto-csp-patch] ERROR (--strict): no valid LOGTO_EXTRA_FRAME_ANCESTOR provided
  ```
- **Trivy 配置扫描**（`aquasec/trivy:latest config gateway/ --severity HIGH,CRITICAL --exit-code 1`）：
  - 首次检出 `DS-0002 (HIGH)`（`gateway/logto/Dockerfile` 缺非 root `USER`），已补 `chown -R node:node /etc/logto/packages/core/build` + `USER node`；
  - 复扫结果：`logto/Dockerfile` **0 misconfigurations（HIGH: 0, CRITICAL: 0）**。

### 3.4 远端 PG19 隔离库 `w5_omnipg_test` 实测结果

- 实测环境：`PostgreSQL 19.0 (Ubuntu 19.0-2.pgdg26.04+1)`；
- 执行中抓到并修复 **1 项权限链问题**：`platform.*` 只读投影视图 `ALTER OWNER TO omnipg_logto_reader` 后，需授予 `app_owner` **`WITH GRANT OPTION`**，否则 `zz_grant_all.sql` 以 `app_owner` 执行 `GRANT SELECT ON platform.users ... TO role_admin` 静默告警（已同步修复 `scripts/init-logto-reader.sh`）；
- 复测输出：
  ```text
  MIGRATIONS_SUMMARY: ok=14 warn=0
  VIEWS_APPLY_SUMMARY: ok=33 fail=0
  PRIVILEGES_APPLY=OK
  VIEWS_TOTAL=31 INVOKER_TRUE=31 MISSING=0
  PUB_FUNC|0
  PUB_VIEW|0
  GUEST_VIEW|0
  ANON_VIEW|0
  MEMBER_SENSITIVE_SELECT|0
  ADMIN_VIEW_SELECT|31
  NEW_TENANT_ORG_INDEXES|10
  CLUSTER_ROLES_UNCHANGED=OK
  CLEANUP_DONE=OK
  ```
  > 注：`STALE_DUP_INDEXES|3` 仅因 `078_dedup_tenant_org_indexes.sql` 在删除旧重复索引后沿用了清晰的 `idx_position_tenant` / `idx_user_position_tenant` / `idx_user_profile_tenant` 命名在真正的 `(tenant_id)` 列上重建；5 张表的 `organization_id` 与 `tenant_id` 共 **10 条独立索引，0 重复**。

### 3.5 Pigsty v4.7.0 / W0 A-4 / W1 实证移交项落盘确认

- **W0 A-4 全部参数已回写 `infra/pigsty.yml.tpl`**：`pg_libs`、`cron.database_name: app_db`、`cron.timezone: UTC`、`pg_stat_statements.*`、`track_io_timing: on`、`track_functions: pl`、`random_page_cost: 1.1`、`auto_explain.log_analyze: off`、`auto_explain.log_parameter_max_length: 0`、`pgaudit.*` 受限模式（`ddl, role` / `log_parameter: off` / `role: auditor`）、`log_connections`/`log_disconnections`/`log_lock_waits`/`log_temp_files`/`log_min_duration_statement`；
- **W1 6 项发现全部落盘**：移除 `pg_default_hba_rules`（消除 `{addr: world}`）+ 显式 `0.0.0.0/0` & `::/0` `reject`；显式声明 `node_cluster: pg-meta` 避免同机 `vault` 覆盖 `cls`；Docker `daemon.json` 限 `max-size: 20m / max-file: 3`；Patroni DCS 对齐 `max_connections=150` / `shared_buffers=3GB` / `auto_explain.log_analyze=off` / `track_functions=pl`；注释提醒 `infra` 追开 `80/tcp` 需部署后用 `ufw status verbose` 核查；注释说明 OpenBao v2.7.3 声明式 `audit/` 无需 API 重复启用；
- **W3-Part 1 移交项**：显式包含 `safeupdate` 装包但不入 `pg_libs`（仅 3 个 `authenticator_*` 设 `session_preload_libraries: safeupdate`）；精简 10 角色与附录 B.2 角色级超时/`jit=off`。

---

## 4. 合并与下游子模块升级前的注意事项

1. **主控合并放行前**：确认本分支 `feat/pg19-pigsty47-3plane` 在 GitHub Actions 触发 CI 全绿（尤其 `secret-guard` Gitleaks、`infra-check`、`gateway-check` Trivy、`db-migrate-test` PG19/PG18 矩阵）。
2. **打正式 Tag 前（建议 `v1.0.0`）**：
   - 在仓库 GitHub Settings → Environments 创建 `production` 环境并配置 Required Reviewers；
   - 配置部署机 Secrets：`SSH_KNOWN_HOSTS`（固定目标机指纹）、`SSH_PRIVATE_KEY`、`DB_SERVER_HOST`、`GATEWAY_SERVER_HOST`、`SERVER_USER`，并在目标机 OpenBao `secret/<project>/<env>/{db,gateway,logto}` 全量重生成所有曾暴露历史密钥。
3. **PG19 目标机首次补装提醒**：按 W3-Part 1 实测移交，在目标机执行 `pig ext add safeupdate -v 19` 后再开启 `authenticator_*` 的 `session_preload_libraries='safeupdate'`；单机部署若启用 `vault` 组，确认 `node_cluster: pg-meta` 未被覆盖，并核查 `ufw status verbose`。
4. **下游业务仓升级子模块指针时**：
   - 按 `scripts/init-logto-reader.sh` 最新 `WITH GRANT OPTION` 重放一次投影视图权限；
   - 在下游叠加 `deploy/env/*.yaml` 提供 3 平面各自的 `PGRST_*_SCHEMAS`、`PUBLIC/ADMIN/SERVICE_API_RESOURCE` 与 CORS 域名白名单，并在 `gateway/logto/Dockerfile` 的构建参数传入实际管理台 origin。
   - **生产禁止启用 `vibe` / `redis` / `etcd` / Swagger UI / `:9180` Admin API。**
   - 另提醒：本仓 `scripts/init-apisix-routes.sh` 为旧开发态 Traditional 模式脚本（含历史备注），生产已彻底切至 APISIX Standalone YAML（`gateway/apisix/apisix.yaml.tpl`），后续可在 v1.1 清理开发脚本历史注释与 7 个已移除扩展的旧 wiki 页面。
