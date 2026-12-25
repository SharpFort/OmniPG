-- tests/security/test_v111_definer_p1.sql
-- Targeted regression tests for OmniPG v1.1.1 SECURITY DEFINER P1/P2 fixes:
--   1) api_v1_platform.get_config(text): tenant isolation + STABLE + private denial
--   2) api_v1_platform.webhook_logto(jsonb): fail-closed on unset/empty/blank/invalid/missing proof
--   3) platform.process_webhook_logto_event(jsonb): denied to PUBLIC and API roles
--   4) api_v1_platform.rpc_replay_webhook_event(uuid): works under enforced GUC without header
--
-- Runs inside a single transaction ending with ROLLBACK (no leftover data).

BEGIN;

-- Test fixtures (executed as database superuser / app_owner)
INSERT INTO public.tenants (id, name)
VALUES ('default', 'Default'), ('tenant_b', 'Tenant B')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.users (tenant_id, id, username)
VALUES ('default', 'u_v111_test', 'v111_user')
ON CONFLICT (id) DO NOTHING;

INSERT INTO platform.app_config (tenant_id, config_key, config_value, config_type, is_public)
VALUES
    ('default', 'v111.default.public', 'default_pub_val', 'string', true),
    ('tenant_b', 'v111.tenant_b.public', 'tenant_b_pub_val', 'string', true),
    ('default', 'v111.default.private', 'default_priv_val', 'string', false);

-- ---------------------------------------------------------------------------
-- 1) Fail-closed webhook_logto when app.webhook_internal_secret is truly unset
--    (must run BEFORE any set_config('app.webhook_internal_secret', ...) call)
-- ---------------------------------------------------------------------------
SET LOCAL ROLE web_anon;
DO $$
BEGIN
    BEGIN
        PERFORM api_v1_platform.webhook_logto('{"event":"PostSignIn","hookId":"h0","userId":"u_v111_test"}'::jsonb);
        RAISE EXCEPTION 'FAIL: webhook_logto allowed call with unset GUC';
    EXCEPTION WHEN insufficient_privilege THEN
        NULL;
    END;

    -- Client-sent empty header still must be rejected when GUC is unset
    PERFORM set_config('request.headers', '{"x-webhook-verified":""}', true);
    BEGIN
        PERFORM api_v1_platform.webhook_logto('{"event":"PostSignIn","hookId":"h0b","userId":"u_v111_test"}'::jsonb);
        RAISE EXCEPTION 'FAIL: webhook_logto allowed call with unset GUC and empty header';
    EXCEPTION WHEN insufficient_privilege THEN
        NULL;
    END;
END $$;
RESET ROLE;

-- ---------------------------------------------------------------------------
-- 2) Internal helper privilege check + get_config tenant isolation & STABLE
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_vol "char";
BEGIN
    SELECT p.provolatile INTO v_vol
      FROM pg_proc p
      JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'api_v1_platform'
       AND p.proname = 'get_config'
       AND p.proargtypes = '25'::oidvector;
    IF v_vol IS DISTINCT FROM 's' THEN
        RAISE EXCEPTION 'FAIL: get_config(text) should be STABLE, got %', v_vol;
    END IF;

    IF has_function_privilege('public', 'platform.process_webhook_logto_event(jsonb)', 'EXECUTE')
       OR has_function_privilege('web_anon', 'platform.process_webhook_logto_event(jsonb)', 'EXECUTE')
       OR has_function_privilege('role_member', 'platform.process_webhook_logto_event(jsonb)', 'EXECUTE')
       OR has_function_privilege('role_admin', 'platform.process_webhook_logto_event(jsonb)', 'EXECUTE') THEN
        RAISE EXCEPTION 'FAIL: process_webhook_logto_event(jsonb) must not be executable by PUBLIC or API roles';
    END IF;
END $$;

-- web_anon without JWT claims -> defaults to tenant 'default'
SET LOCAL ROLE web_anon;
DO $$
DECLARE
    v_val json;
BEGIN
    PERFORM set_config('request.jwt.claims', '', true);
    v_val := api_v1_platform.get_config('v111.default.public');
    IF v_val->>'config_value' IS DISTINCT FROM 'default_pub_val' THEN
        RAISE EXCEPTION 'FAIL: web_anon could not read default public config: %', v_val;
    END IF;

    v_val := api_v1_platform.get_config('v111.tenant_b.public');
    IF v_val IS NOT NULL THEN
        RAISE EXCEPTION 'FAIL: web_anon cross-tenant read leaked tenant_b config: %', v_val;
    END IF;

    v_val := api_v1_platform.get_config('v111.default.private');
    IF v_val IS NOT NULL THEN
        RAISE EXCEPTION 'FAIL: web_anon read private config: %', v_val;
    END IF;
END $$;
RESET ROLE;

-- role_member scoped to tenant_b
SET LOCAL ROLE role_member;
DO $$
DECLARE
    v_val json;
BEGIN
    PERFORM set_config('request.jwt.claims', '{"sub":"u_v111_test","tenant_id":"tenant_b"}', true);
    v_val := api_v1_platform.get_config('v111.tenant_b.public');
    IF v_val->>'config_value' IS DISTINCT FROM 'tenant_b_pub_val' THEN
        RAISE EXCEPTION 'FAIL: role_member(tenant_b) could not read own public config: %', v_val;
    END IF;

    v_val := api_v1_platform.get_config('v111.default.public');
    IF v_val IS NOT NULL THEN
        RAISE EXCEPTION 'FAIL: role_member(tenant_b) cross-tenant read leaked default config: %', v_val;
    END IF;

    v_val := api_v1_platform.get_config('v111.default.private');
    IF v_val IS NOT NULL THEN
        RAISE EXCEPTION 'FAIL: role_member(tenant_b) read private config: %', v_val;
    END IF;
END $$;
RESET ROLE;

-- role_admin scoped to tenant_b still sees only tenant_b through public RPC get_config
SET LOCAL ROLE role_admin;
DO $$
DECLARE
    v_val json;
BEGIN
    PERFORM set_config('request.jwt.claims', '{"sub":"admin_v111","tenant_id":"tenant_b","roles":["role_super_admin"]}', true);
    v_val := api_v1_platform.get_config('v111.default.public');
    IF v_val IS NOT NULL THEN
        RAISE EXCEPTION 'FAIL: get_config leaked default config to tenant_b admin session: %', v_val;
    END IF;
END $$;
RESET ROLE;

-- ---------------------------------------------------------------------------
-- 3) webhook_logto GUC blank / missing / malformed / wrong / valid proof tests
-- ---------------------------------------------------------------------------
SELECT set_config('app.webhook_internal_secret', '', true);
SET LOCAL ROLE web_anon;
DO $$
BEGIN
    PERFORM set_config('request.headers', '{"x-webhook-verified":""}', true);
    BEGIN
        PERFORM api_v1_platform.webhook_logto('{"event":"PostSignIn","hookId":"h1","userId":"u_v111_test"}'::jsonb);
        RAISE EXCEPTION 'FAIL: webhook_logto allowed empty GUC';
    EXCEPTION WHEN insufficient_privilege THEN
        NULL;
    END;
END $$;
RESET ROLE;

SELECT set_config('app.webhook_internal_secret', '   ', true);
SET LOCAL ROLE web_anon;
DO $$
BEGIN
    PERFORM set_config('request.headers', '{"x-webhook-verified":"   "}', true);
    BEGIN
        PERFORM api_v1_platform.webhook_logto('{"event":"PostSignIn","hookId":"h2","userId":"u_v111_test"}'::jsonb);
        RAISE EXCEPTION 'FAIL: webhook_logto allowed whitespace-only GUC';
    EXCEPTION WHEN insufficient_privilege THEN
        NULL;
    END;
END $$;
RESET ROLE;

-- Generate an ephemeral runtime proof token (no hardcoded secret literal)
SELECT set_config('app.webhook_internal_secret', pg_catalog.gen_random_uuid()::text, true);
SET LOCAL ROLE web_anon;
DO $$
DECLARE
    v_res jsonb;
BEGIN
    -- Missing header
    PERFORM set_config('request.headers', '{}', true);
    BEGIN
        PERFORM api_v1_platform.webhook_logto('{"event":"PostSignIn","hookId":"h3","userId":"u_v111_test"}'::jsonb);
        RAISE EXCEPTION 'FAIL: webhook_logto allowed missing header';
    EXCEPTION WHEN insufficient_privilege THEN
        NULL;
    END;

    -- Malformed JSON headers
    PERFORM set_config('request.headers', '{invalid-json', true);
    BEGIN
        PERFORM api_v1_platform.webhook_logto('{"event":"PostSignIn","hookId":"h4","userId":"u_v111_test"}'::jsonb);
        RAISE EXCEPTION 'FAIL: webhook_logto allowed malformed request.headers';
    EXCEPTION WHEN insufficient_privilege THEN
        NULL;
    END;

    -- Wrong proof value
    PERFORM set_config('request.headers', '{"x-webhook-verified":"mismatch"}', true);
    BEGIN
        PERFORM api_v1_platform.webhook_logto('{"event":"PostSignIn","hookId":"h5","userId":"u_v111_test"}'::jsonb);
        RAISE EXCEPTION 'FAIL: webhook_logto allowed wrong proof header';
    EXCEPTION WHEN insufficient_privilege THEN
        NULL;
    END;

    -- Valid proof value succeeds
    PERFORM set_config(
        'request.headers',
        pg_catalog.jsonb_build_object(
            'x-webhook-verified',
            current_setting('app.webhook_internal_secret', true)
        )::text,
        true
    );
    v_res := api_v1_platform.webhook_logto(
        '{"event":"PostSignIn","hookId":"h_valid","createdAt":"2026-12-25T12:00:00Z","userId":"u_v111_test","tenantId":"default","user":{"identities":{"email":{}}}}'::jsonb
    );
    IF COALESCE((v_res->>'ok')::boolean, false) IS NOT TRUE
       OR COALESCE((v_res->>'degraded')::boolean, true) IS NOT FALSE
       OR COALESCE((v_res->>'ignored')::boolean, true) IS NOT FALSE THEN
        RAISE EXCEPTION 'FAIL: webhook_logto valid proof unexpected response: %', v_res;
    END IF;
END $$;
RESET ROLE;

-- ---------------------------------------------------------------------------
-- 4) rpc_replay_webhook_event compatibility under enforced GUC without header
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_event_id uuid;
BEGIN
    SELECT id INTO v_event_id
      FROM platform.webhook_event_log
     WHERE hook_id = 'h_valid'
     LIMIT 1;
    IF v_event_id IS NULL THEN
        RAISE EXCEPTION 'FAIL: webhook_event_log missing h_valid row';
    END IF;
    PERFORM set_config('test.v111_event_id', v_event_id::text, true);
END $$;

-- Ensure request.headers has NO x-webhook-verified proof
SELECT set_config('request.headers', '{}', true);

SET LOCAL ROLE role_admin;
DO $$
DECLARE
    v_event_id uuid := current_setting('test.v111_event_id')::uuid;
    v_res      json;
BEGIN
    -- Non-super-admin must be denied
    PERFORM set_config('request.jwt.claims', '{"sub":"admin_v111","tenant_id":"default","roles":["role_admin"]}', true);
    BEGIN
        PERFORM api_v1_platform.rpc_replay_webhook_event(v_event_id);
        RAISE EXCEPTION 'FAIL: rpc_replay_webhook_event allowed non-super-admin';
    EXCEPTION WHEN insufficient_privilege THEN
        NULL;
    END;

    -- Super-admin succeeds even though GUC is enforced and x-webhook-verified header is absent
    PERFORM set_config('request.jwt.claims', '{"sub":"sa_v111","tenant_id":"default","roles":["role_super_admin"]}', true);
    v_res := api_v1_platform.rpc_replay_webhook_event(v_event_id);
    IF COALESCE((v_res->>'ok')::boolean, false) IS NOT TRUE
       OR v_res->>'event' IS DISTINCT FROM 'PostSignIn' THEN
        RAISE EXCEPTION 'FAIL: rpc_replay_webhook_event unexpected response: %', v_res;
    END IF;

    -- External webhook_logto remains strictly blocked for role_admin without header
    BEGIN
        PERFORM api_v1_platform.webhook_logto('{"event":"PostSignIn","hookId":"h_direct_admin","userId":"u_v111_test"}'::jsonb);
        RAISE EXCEPTION 'FAIL: role_admin bypassed webhook_logto without header';
    EXCEPTION WHEN insufficient_privilege THEN
        NULL;
    END;
END $$;
RESET ROLE;

-- Verify replay wrote audit log entry and two PostSignIn login_log entries (original + replay)
DO $$
DECLARE
    v_audit_cnt int;
    v_login_cnt int;
BEGIN
    SELECT count(*) INTO v_audit_cnt
      FROM platform.audit_log
     WHERE module = 'webhook' AND action = 'replay' AND result = 'success';
    SELECT count(*) INTO v_login_cnt
      FROM platform.login_log
     WHERE user_id = 'u_v111_test' AND logto_event = 'PostSignIn';
    IF v_audit_cnt < 1 OR v_login_cnt < 2 THEN
        RAISE EXCEPTION 'FAIL: expected audit_cnt>=1 and login_cnt>=2, got audit=%, login=%',
            v_audit_cnt, v_login_cnt;
    END IF;
    RAISE NOTICE 'TEST_V111_DEFINER_P1=PASS (audit=%, login=%)', v_audit_cnt, v_login_cnt;
END $$;

ROLLBACK;
