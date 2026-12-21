-- =============================================================================
-- api_v1_platform: Zero-trust PUBLIC EXECUTE revocation (3-plane 10-role model)
-- Removes all PUBLIC, role_guest, and role_editor grants.
-- Admin plane (role_admin) receives full api_v1_platform RPC execution.
-- Public plane (role_member) receives only self-service RPCs.
-- Anonymous (web_anon) receives only minimal public config bootstrap RPCs.
-- =============================================================================

REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA api_v1_platform FROM PUBLIC;

-- Prevent future functions from granting EXECUTE to PUBLIC
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner IN SCHEMA api_v1_platform
    REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;

-- Grant full API RPC execution to admin plane role
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA api_v1_platform TO role_admin;

-- Revoke broad access from member/anon explicitly (defense-in-depth)
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA api_v1_platform FROM role_member, web_anon;

-- Minimal self-service RPCs for authenticated end-users (role_member)
DO $$
DECLARE
    fn text;
BEGIN
    FOREACH fn IN ARRAY ARRAY[
        'api_v1_platform.get_config(text)',
        'api_v1_platform.get_all_public_configs()',
        'api_v1_platform.get_current_user()',
        'api_v1_platform.get_user_profile()',
        'api_v1_platform.update_user_profile(jsonb)',
        'api_v1_platform.get_user_menu()',
        'api_v1_platform.get_user_roles(text)',
        'api_v1_platform.ensure_user()'
    ] LOOP
        IF to_regprocedure(fn) IS NOT NULL THEN
            EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO role_member', fn);
        END IF;
    END LOOP;

    -- Minimal bootstrap RPCs for unauthenticated public requests (web_anon)
    -- NOTE: webhook_logto is ONLY reachable via APISIX after constant-time HMAC-SHA256
    -- verification and X-Webhook-Verified shared-secret header injection (fail-closed).
    FOREACH fn IN ARRAY ARRAY[
        'api_v1_platform.get_config(text)',
        'api_v1_platform.get_all_public_configs()',
        'api_v1_platform.webhook_logto(jsonb)'
    ] LOOP
        IF to_regprocedure(fn) IS NOT NULL THEN
            EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO web_anon', fn);
        END IF;
    END LOOP;
END $$;
