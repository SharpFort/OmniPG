-- db/api_v1/platform/rpc/rpc_get_config.sql
-- 获取单个配置（公开配置，前端可调用）

CREATE OR REPLACE FUNCTION api_v1_platform.get_config(p_config_key text)
RETURNS json
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = platform, ext, pg_temp
AS $$
DECLARE
    v_result json;
BEGIN
    SELECT json_build_object(
        'config_key', config_key,
        'config_value', config_value,
        'config_type', config_type
    ) INTO v_result
    FROM platform.app_config
    WHERE config_key = p_config_key
      AND is_public = TRUE
      -- Tenant boundary (v1.1.1 P1 fix): app_config.tenant_id is NOT NULL DEFAULT 'default'
      -- (no null-tenant global rows). Match get_all_public_configs() so web_anon bootstrap
      -- still reads 'default' while blocking cross-tenant reads.
      AND tenant_id = current_logto_tenant_id();

    RETURN v_result;
END;
$$;
COMMENT ON FUNCTION api_v1_platform.get_config(text) IS '获取单个公开配置';
GRANT EXECUTE ON FUNCTION api_v1_platform.get_config(text) TO authenticated;
