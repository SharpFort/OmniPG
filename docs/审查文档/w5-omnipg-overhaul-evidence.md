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

---

## 5. Dispatch #05B-Fix 二次修复实证（5 处 P0/P1 缺陷全量清零）

> 全部修复已提交至 **`feat/pg19-pigsty47-3plane`** 分支（仍未合入 `main`、未打 tag、未碰下游业务仓或子模块指针）。

### 5.1 修复清单与验证结果总表

| # | 级别 | 缺陷 | 修复摘要 | 实证结果 | 判定 |
| ---: | :---: | :--- | :--- | :--- | :---: |
| 1 | **P0** | `pigsty.yml.tpl` HBA 格式不符 Pigsty v4.7.0 且缺系统/Logto 租户账号 | 只读核实远端 `/home/admin/pigsty/roles/pgsql/templates/pg_hba.conf` Jinja2 源码（识别 `{user, db, addr, auth, title, order}` 或 `{title, role, order, rules: [...]}`）；重写 `infra/pigsty.yml.tpl` 与 `infra/pigsty.phase2.example.yml`：剔除 `{addr: world}` 放行规则，保留 `postgres`/`replicator`/`dbuser_monitor`/`dbuser_dba`，补齐 `app_migrator`、3× `authenticator_*`、`logto`、`logto_tenant_app_db_default`、`logto_tenant_app_db_admin`，底部显式 `0.0.0.0/0` 与 `::/0` `reject`；`render-config.sh` 保留 Pigsty 内置 `${dbsu}`/`${repl}`/`${monitor}`/`${admin}` | 用远端真实 `roles/pgsql/templates/pg_hba.conf` Jinja2 渲染：`PIGSTY_V47_HBA_RENDER_CHECK=PASS (rules=32)`，无任何 `0.0.0.0/0` 放行，11 个必需账号全部命中 | **PASS** |
| 2 | **P0** | `pg_users` 顺序引用未建角色 | 重排 `pg_users`：先定义 8 个 `NOLOGIN` 目标角色（`app_owner`, `auditor`, `web_anon`, `role_member`, `role_admin`, `role_files_service`, `omnipg_logto_reader`, `logto_locker`），再定义 5 个 `LOGIN` 角色（`authenticator_public`, `authenticator_admin`, `authenticator_service`, `app_migrator`, `logto`） | `PG_USERS_ORDER=OK`（0 前向引用）；`scripts/render-config.sh development` → **`RENDER_ZERO_DIFF=OK`**；`scripts/check-extensions.sh` 14 项全绿 | **PASS** |
| 3 | **P0** | `apisix.yaml.tpl` 3 处网关逻辑缺陷（`OPTIONS` 401、覆写 `Prefer`、Webhook 断链/占位符） | ① `admin_api`/`service_api` `phase: access` 首行放行 `OPTIONS` 预检；② 移除 `proxy-rewrite.headers.set.Prefer`，改为 `phase: rewrite` 仅将 `count=exact` 子项替换为 `count=estimated`，保留其余指令且无 `Prefer` 不注入；③ `logto_webhook` 校验 `secret`/`internal_proof` 为空或以 `${` 开头即返回 `503`，清除客户端 `X-Webhook-Verified` 防伪造，经恒定时间 HMAC-SHA256 通过后设 `Accept-Profile`/`Content-Profile: api_v1_platform`、剥离 `Authorization`、注入 `X-Webhook-Verified` 并转发至 `postgrest-public`（`172.20.0.11:3000`）；同步更新 `99_revoke_public.sql` 与 `rpc_webhook_logto.sql`（**实测抓到并修复**外层 `EXCEPTION WHEN OTHERS` 吞掉 `42501` 的 bug，补 `WHEN insufficient_privilege THEN RAISE;`） | APISIX 3.17.0 实测全绿：`OPTIONS` 预检 `200` + `ACAO=https://admin.example.com`；`Prefer` 精准改写保留 `return=representation` 与 `resolution=merge-duplicates`；未传入 `Prefer` 时 `has_prefer=False`；未渲染密钥返回 `503`；E2E 实测未签名+伪造头 `401`、直连绕过 PostgREST `401` (`42501`)、合法 HMAC 穿透 APISIX+PostgREST v14.15+PG 返回 `200 {"ok": true, "ignored": false, "degraded": false}` | **PASS** |
| 4 | **P1** | PostgREST v14.15 distroless 镜像无 `sh`/`wget` | 实测确认镜像无 `/bin/sh`（`RC=127`），仅提供原生 `--ready`；将 3 个 `postgrest-*` 服务的 `healthcheck.test` 改为 `["CMD", "/bin/postgrest", "--ready"]`（保留 `PGRST_SERVER_HOST=0.0.0.0`） | 实跑 `docker compose up -d`（含 `read_only: true`, `cap_drop: [ALL]`, `no-new-privileges:true`）：**`FIX4_POSTGREST_HEALTHCHECK_STATUS=healthy`**；`trivy config gateway/` → `logto/Dockerfile` **0 HIGH / 0 CRITICAL** | **PASS** |
| 5 | **P1** | `.github/workflows/ci.yml` 使用不存在的 `dbmate ... up --dry-run` | 移除 `--dry-run`，补齐 CI PG 容器最小角色/schema/`ext` 扩展/Logto `public.*` stub 表初始化，真正执行 `dbmate -e "" --no-dump-schema -d db/migrations/platform up` + `src` + `api_v1` 视图/权限 + 硬断言（`security_invoker=true`、零 `PUBLIC`/`guest`/`anon` 授权、10 条索引、`webhook_logto` 权限） | 远端 PG19 `w5_omnipg_test` 实跑 `dbmate version 2.39.0`：`064` → `078` 全部 15 条迁移 **0 报错通过**；`CI_ASSERT_PASS: views=31, missing_invoker=0, pub_fn=0, pub_v=0, guest_v=0, anon_v=0, mem_sens=0, idx=10, webhook_web_anon_exec=t`；测试完毕已立即销毁隔离库（`CLEANUP_FIX5=OK`） | **PASS** |

### 5.2 关键实证输出摘录

#### Pigsty v4.7.0 Jinja2 真实渲染的 `pg_hba.conf`（32 条有效规则，无 `0.0.0.0/0` 放行）
```text
local    all                postgres                              ident
local    replication        postgres                              ident
local    replication        replicator                            scram-sha-256
host     replication        replicator         127.0.0.1/32       scram-sha-256
host     replication        replicator         ::1/128            scram-sha-256
host     replication        replicator         10.0.0.0/8         scram-sha-256
host     replication        replicator         172.16.0.0/12      scram-sha-256
host     replication        replicator         192.168.0.0/16     scram-sha-256
host     postgres           replicator         10.0.0.0/8         scram-sha-256
host     postgres           replicator         172.16.0.0/12      scram-sha-256
host     postgres           replicator         192.168.0.0/16     scram-sha-256
local    all                dbuser_monitor                        scram-sha-256
host     all                dbuser_monitor     127.0.0.1/32       scram-sha-256
host     all                dbuser_monitor     ::1/128            scram-sha-256
host     all                dbuser_monitor     127.0.0.1/32       scram-sha-256
local    all                dbuser_dba                            scram-sha-256
host     all                dbuser_dba         127.0.0.1/32       scram-sha-256
host     all                dbuser_dba         ::1/128            scram-sha-256
host     all                dbuser_dba         10.0.0.0/8         scram-sha-256
host     all                dbuser_dba         172.16.0.0/12      scram-sha-256
host     all                dbuser_dba         192.168.0.0/16     scram-sha-256
local    app_db             app_migrator                          scram-sha-256
host     app_db             app_migrator       127.0.0.1/32       scram-sha-256
host     app_db             app_migrator       ::1/128            scram-sha-256
host     app_db             authenticator_public 172.20.0.11/32     scram-sha-256
host     app_db             authenticator_admin 172.20.0.12/32     scram-sha-256
host     app_db             authenticator_service 172.20.0.13/32     scram-sha-256
host     app_db             logto              172.20.0.9/32      scram-sha-256
host     app_db             logto_tenant_app_db_default 172.20.0.9/32      scram-sha-256
host     app_db             logto_tenant_app_db_admin 172.20.0.9/32      scram-sha-256
host     all                all                0.0.0.0/0          reject
host     all                all                ::/0               reject
```

#### APISIX 3.17.0 Standalone + PostgREST v14.15 + PG 实测输出
```text
TEST1_ADMIN_OPTIONS: status=200 acao=https://admin.example.com
TEST2_ADMIN_NO_JWT: status=401 body={"error":"missing_bearer_token"}
TEST3_SERVICE_OPTIONS: status=200
TEST4_PREFER_SURGICAL: status=200 prefer='return=representation, count=estimated, resolution=merge-duplicates'
TEST5_NO_PREFER_INJECTED: status=200 has_prefer=False
TEST6_WEBHOOK_FORGED_UNSIGNED: status=401 body={"error":"invalid_signature"}
TEST7_WEBHOOK_VALID_HMAC: status=200 accept_profile=api_v1_platform content_profile=api_v1_platform has_auth=False verified_match=True
TEST8_WEBHOOK_UNRENDERED_SECRET: status=503 body={"error":"webhook_not_configured"}
ALL_APISIX_LIVE_TESTS=PASS

FIX4_POSTGREST_HEALTHCHECK_STATUS=healthy
E2E_WEBHOOK_UNSIGNED_FORGED: status=401 body={"error":"invalid_signature"}
E2E_WEBHOOK_BYPASS_DIRECT_NO_PROOF: status=401 body={"code":"42501","details":null,"hint":null,"message":"Forbidden: missing or invalid internal webhook proof"}
E2E_WEBHOOK_VALID_HMAC: status=200 body={"ok": true, "ignored": false, "degraded": false}
FIX3_AND_FIX4_E2E=PASS
```
> 注：生产部署时请在数据库侧同步配置 `ALTER DATABASE app_db SET app.webhook_internal_secret = '<FROM_OPENBAO>';`（与 APISIX `apisix.yaml` 注入的 `WEBHOOK_INTERNAL_SECRET` 同源），以启用双层防绕过校验；`rpc_webhook_logto` 使用 `WHEN insufficient_privilege THEN RAISE;` 保证直连绕过绝不被外层异常吞为 `200 ok:false`。

#### PostgREST v14.15 镜像兼容性备忘
- 当未显式设置 `PGRST_SERVER_HOST` 时（默认 `"!4"`），`/bin/postgrest --ready` 会报错：`The '--ready' flag cannot be used when server-host is configured as "!4"`；显式设置 `PGRST_SERVER_HOST: "0.0.0.0"`（已在 `gateway/docker-compose.prod.yml` 固化）后 exec-form `["CMD", "/bin/postgrest", "--ready"]` 正常判定 `healthy`。
