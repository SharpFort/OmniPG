-- =============================================================================
-- api_v1_platform: Three-plane minimum-privilege grants (10-role model)
--   - All api_v1_platform views use WITH (security_invoker = true).
--   - Zero PUBLIC, role_guest, or role_editor grants.
--   - Admin plane (role_admin): admin views, audit/login/config/stats, CRUD on owned tables.
--   - Public plane (role_member): read-only public/catalog views (no users/audit/login/stats).
--   - Anonymous (web_anon): NO table/view SELECT (minimal bootstrap RPCs only).
--   - Logto read-only projection views remain read-only for ALL API roles.
-- =============================================================================

-- Schema usage
REVOKE ALL ON SCHEMA api_v1_platform FROM PUBLIC;
GRANT USAGE ON SCHEMA api_v1_platform TO role_admin, role_member, web_anon;
GRANT USAGE ON SCHEMA platform TO role_admin, role_member, web_anon;
GRANT USAGE ON SCHEMA ext TO role_admin, role_member, role_files_service, web_anon;

-- Clear baseline table/view grants before applying explicit allowlist
REVOKE ALL ON ALL TABLES IN SCHEMA api_v1_platform FROM PUBLIC, web_anon, role_member, role_admin;

-- -----------------------------------------------------------------------------
-- 1. Admin plane (role_admin): platform administration views + backing objects
-- -----------------------------------------------------------------------------
GRANT SELECT ON ALL TABLES IN SCHEMA api_v1_platform TO role_admin;

-- Backing platform tables & projection views required by security_invoker views
GRANT SELECT ON
    platform.app_config,
    platform.audit_log,
    platform.cron_job_log,
    platform.department,
    platform.dict_data,
    platform.dict_type,
    platform.iam_menu,
    platform.iam_role_menu,
    platform.login_log,
    platform.organizations,
    platform."position",
    platform.role,
    platform.tenant_role,
    platform.tenants,
    platform.user_position,
    platform.user_profile,
    platform.user_role,
    platform.user_tenants,
    platform.users
TO role_admin;

-- Admin DML on platform-owned mutable tables (never on Logto read-only projections)
GRANT INSERT, UPDATE ON api_v1_platform.department TO role_admin;
GRANT INSERT, UPDATE ON api_v1_platform.iam_menu TO role_admin;
GRANT INSERT, UPDATE ON api_v1_platform.iam_role_menu TO role_admin;
GRANT INSERT, UPDATE ON api_v1_platform.config_admin TO role_admin;
GRANT INSERT, UPDATE ON platform.department TO role_admin;
GRANT INSERT, UPDATE ON platform.iam_menu TO role_admin;
GRANT INSERT, UPDATE ON platform.iam_role_menu TO role_admin;
GRANT INSERT, UPDATE ON platform.app_config TO role_admin;

-- Enforce soft-delete & read-only Logto projection views
REVOKE DELETE ON ALL TABLES IN SCHEMA api_v1_platform FROM role_admin;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON
    api_v1_platform.users,
    api_v1_platform.role,
    api_v1_platform.tenants,
    api_v1_platform.tenant_role,
    api_v1_platform.organizations,
    api_v1_platform.user_tenants
FROM role_admin, role_member, web_anon;

-- -----------------------------------------------------------------------------
-- 2. Public plane (role_member): read-only safe catalog & tenant-scoped views
--    Explicitly EXCLUDED: users, v_user_list, v_user_roles, v_user_role_detail,
--    v_role_users, audit_log, v_audit_log_*, login_log, v_login_log,
--    config_admin, v_system_stats*, cron_job_log.
-- -----------------------------------------------------------------------------
GRANT SELECT ON
    api_v1_platform.app_config,
    api_v1_platform.dict_type,
    api_v1_platform.dict_data,
    api_v1_platform.v_dict_list,
    api_v1_platform.iam_menu,
    api_v1_platform.department,
    api_v1_platform.position,
    api_v1_platform.organizations
TO role_member;

GRANT SELECT ON
    platform.app_config,
    platform.dict_type,
    platform.dict_data,
    platform.iam_menu,
    platform.department,
    platform."position",
    platform.organizations
TO role_member;

-- Defense-in-depth revokes for sensitive views
REVOKE ALL ON
    api_v1_platform.users,
    api_v1_platform.v_user_list,
    api_v1_platform.v_user_roles,
    api_v1_platform.v_user_role_detail,
    api_v1_platform.v_role_users,
    api_v1_platform.audit_log,
    api_v1_platform.v_audit_log_detail,
    api_v1_platform.v_audit_log_timeline,
    api_v1_platform.login_log,
    api_v1_platform.v_login_log,
    api_v1_platform.config_admin,
    api_v1_platform.v_system_stats,
    api_v1_platform.v_system_stats_realtime,
    api_v1_platform.cron_job_log
FROM role_member, web_anon, PUBLIC;

-- Audit/login RPCs strictly admin-only
DO $$
DECLARE
    fn text;
BEGIN
    FOREACH fn IN ARRAY ARRAY[
        'api_v1_platform.get_audit_log_timeline(timestamp, timestamp, integer)',
        'api_v1_platform.search_audit_log(text, text, text, timestamptz, timestamptz, int, int)',
        'api_v1_platform.search_login_logs(text, text, timestamptz, timestamptz, int, int)',
        'api_v1_platform.search_users(text, text, text, boolean, int, int)'
    ] LOOP
        IF to_regprocedure(fn) IS NOT NULL THEN
            EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, web_anon, role_member', fn);
            EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO role_admin', fn);
        END IF;
    END LOOP;
END $$;
