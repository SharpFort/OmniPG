-- db/api_v1/platform/views/v_role_menu_detail.sql
-- D27: 角色-菜单明细输出 tenant_id/organization_id 双列。

DROP VIEW IF EXISTS api_v1_platform.v_role_menu_detail CASCADE;
CREATE OR REPLACE VIEW api_v1_platform.v_role_menu_detail WITH (security_invoker = true) AS
SELECT
    rm.id AS role_id,
    rm.tenant_id,
    rm.organization_id,
    rm.menu_id,
    rm.created_at,
    COALESCE(r.role_code, tr.name) AS role_code,
    COALESCE(r.name, tr.name) AS role_name,
    m.menu_name AS menu_name,
    m.menu_type AS menu_type,
    m.api_code AS permission_code,
    m.router AS menu_path,
    m.icon AS menu_icon,
    m.parent_id AS menu_parent_id,
    m.api_url,
    m.api_method,
    m.is_affix
FROM platform.iam_role_menu rm
LEFT JOIN platform.role r ON r.id = rm.role_id AND r.tenant_id = rm.tenant_id
LEFT JOIN platform.tenant_role tr ON tr.id = rm.org_role_id AND tr.tenant_id = rm.tenant_id
JOIN platform.iam_menu m ON m.id = rm.menu_id
-- 租户谓词（2026-11-22 上游安全修复，同批排查）：无谓词时其他租户的角色↔菜单
-- 绑定关系可枚举（菜单树全局，绑定按租户）；超管全量，其余仅本租户（fail-closed）
WHERE is_super_admin() OR rm.tenant_id = current_logto_tenant_id_strict();
ALTER VIEW api_v1_platform.v_role_menu_detail SET (security_invoker = true);
COMMENT ON VIEW api_v1_platform.v_role_menu_detail IS '角色-菜单明细视图（D27：双列输出；租户谓词限定）';
