-- api_v1/platform/rpc/rpc_webhook_logto.sql
-- D25: 同库只读后仅保留 PostSignIn（登录日志）分支；镜像同步事件全部退役。
-- 数据事件（User.*/Role.*/Organization.*/OrganizationRole.*/Membership）不再需要，
-- 用户/角色/租户由 platform 内只读投影视图直读 Logto public 表。

CREATE OR REPLACE FUNCTION api_v1_platform.webhook_logto(jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = platform, ext, pg_temp
AS $$
DECLARE
    v_expected text := NULLIF(current_setting('app.webhook_internal_secret', true), '');
    v_hdrs     jsonb;
    v_got      text;
BEGIN
    -- Fail-closed internal proof check (v1.1.1 P1 fix):
    -- app.webhook_internal_secret GUC must be configured in PostgreSQL and must match
    -- the X-Webhook-Verified header injected by APISIX after HMAC-SHA256 verification.
    -- Direct calls without the GUC or header are always rejected with 42501.
    IF v_expected IS NULL OR btrim(v_expected) = '' THEN
        RAISE EXCEPTION 'Forbidden: internal webhook proof is not configured'
            USING ERRCODE = '42501';
    END IF;

    BEGIN
        v_hdrs := COALESCE(NULLIF(current_setting('request.headers', true), ''), '{}')::jsonb;
        v_got := v_hdrs->>'x-webhook-verified';
    EXCEPTION WHEN OTHERS THEN
        v_got := NULL;
    END;

    -- Compare SHA-256 digests to avoid prefix/length timing leaks; NULL fails closed.
    IF v_got IS NULL
       OR pg_catalog.sha256(pg_catalog.convert_to(v_got, 'UTF8'))
          IS DISTINCT FROM pg_catalog.sha256(pg_catalog.convert_to(v_expected, 'UTF8')) THEN
        RAISE EXCEPTION 'Forbidden: missing or invalid internal webhook proof'
            USING ERRCODE = '42501';
    END IF;

    RETURN platform.process_webhook_logto_event($1);
EXCEPTION
    WHEN insufficient_privilege THEN
        -- Never swallow internal webhook proof failures into 200 ok:false
        RAISE;
END;
$$;
GRANT EXECUTE ON FUNCTION api_v1_platform.webhook_logto(jsonb) TO web_anon;
