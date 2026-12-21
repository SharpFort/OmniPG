-- 078_dedup_tenant_org_indexes.sql
-- Remove 5 duplicate legacy pre-D27 indexes on platform.* tables where
-- 069_d27_tenant_org_columns.sql renamed tenant_id -> organization_id, leaving
-- stale idx_*_tenant indexes pointing at (organization_id) alongside the new
-- idx_*_organization indexes (and blocking creation of real tenant_id indexes
-- for position, user_position, and user_profile).

-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

-- 1. Drop stale pre-D27 duplicate indexes (pointing at organization_id)
DROP INDEX IF EXISTS platform.idx_audit_tenant;
DROP INDEX IF EXISTS platform.idx_dept_tenant;
DROP INDEX IF EXISTS platform.idx_position_tenant;
DROP INDEX IF EXISTS platform.idx_user_position_tenant;
DROP INDEX IF EXISTS platform.idx_user_profile_tenant;

-- 2. Ensure clear, non-duplicate indexes exist on (tenant_id) and (organization_id)
CREATE INDEX IF NOT EXISTS idx_audit_log_organization ON platform.audit_log (organization_id);
CREATE INDEX IF NOT EXISTS idx_audit_log_tenant ON platform.audit_log (tenant_id);
CREATE INDEX IF NOT EXISTS idx_department_organization ON platform.department (organization_id);
CREATE INDEX IF NOT EXISTS idx_department_tenant ON platform.department (tenant_id);
CREATE INDEX IF NOT EXISTS idx_position_organization ON platform."position" (organization_id);
CREATE INDEX IF NOT EXISTS idx_position_tenant ON platform."position" (tenant_id);
CREATE INDEX IF NOT EXISTS idx_user_position_organization ON platform.user_position (organization_id);
CREATE INDEX IF NOT EXISTS idx_user_position_tenant ON platform.user_position (tenant_id);
CREATE INDEX IF NOT EXISTS idx_user_profile_organization ON platform.user_profile (organization_id);
CREATE INDEX IF NOT EXISTS idx_user_profile_tenant ON platform.user_profile (tenant_id);

-- migrate:down
-- Non-destructive down placeholder (re-run 069 if reverting legacy index names)
SELECT 1;
