-- ==============================================================================
-- 初始 Schema 和角色创建（容器首次启动自动执行）
-- ==============================================================================

-- 系统管理 API Schema
--   api_v1_platform: 系统管理 API 暴露层（027 定稿名；视图名 = 底层表名）
CREATE SCHEMA IF NOT EXISTS api_v1_platform;
COMMENT ON SCHEMA api_v1_platform IS '系统管理 API 暴露层（027 定稿：视图名=底层表名）';

-- 业务核心 Schema（40 号方案：Logto 留 public，业务迁出至 platform）
CREATE SCHEMA IF NOT EXISTS platform AUTHORIZATION app_owner;
COMMENT ON SCHEMA platform IS '业务核心层（40 号方案：Logto 留 public，业务迁出 platform）';

-- 扩展宿主 Schema（pgcrypto/pg_trgm/pg_idkit/pgaudit 等扩展统一装在 ext）
CREATE SCHEMA IF NOT EXISTS ext;
COMMENT ON SCHEMA ext IS '扩展宿主（扩展迁出 public）';

-- ==============================================================================
-- 三平面精简 10 角色与成员关系：由 Pigsty infra/pigsty.yml.tpl 唯一管理
--   认证连接角色（LOGIN NOINHERIT + session_preload_libraries='safeupdate'）：
--     authenticator_public  -> [web_anon, role_member]
--     authenticator_admin   -> [role_admin]
--     authenticator_service -> [role_files_service]
--   业务/管理/服务角色（NOLOGIN + jit=off）：
--     web_anon (3s), role_member (5s), role_admin (30s), role_files_service (30s)
--   运维与审计角色：
--     app_owner (NOLOGIN), app_migrator (LOGIN BYPASSRLS, IN ROLE app_owner), auditor (NOLOGIN)
--   IdP 角色：
--     logto (LOGIN CREATEROLE, CONNECTION LIMIT 30), omnipg_logto_reader (NOLOGIN BYPASSRLS), logto_locker (NOLOGIN BYPASSRLS)
-- ==============================================================================

-- Schema 使用权（按三平面最小权限授予，无 role_guest / PUBLIC 授权）
GRANT USAGE ON SCHEMA api_v1_platform TO role_admin, role_member, web_anon;
GRANT USAGE ON SCHEMA platform TO role_admin, role_member, web_anon;
GRANT USAGE ON SCHEMA ext TO app_owner, role_admin, role_member, role_files_service, web_anon;

-- 40 号方案 §4.3：app_owner 默认 search_path 收敛为 platform, ext, pg_temp（不含 public）
ALTER ROLE app_owner SET search_path = platform, ext, pg_temp;

\echo 'Schema initialized (3-plane role baseline managed by Pigsty)'

-- ==============================================================================
-- T7: 原 api_v1.check_token_blacklist 包装函数（PGRST_DB_PRE_REQUEST）已退役
--     D12: 会话/吊销交 Logto；PGRST_DB_PRE_REQUEST 已清空
-- ==============================================================================

