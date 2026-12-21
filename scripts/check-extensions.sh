#!/usr/bin/env bash
# =============================================================================
# check-extensions.sh — Extension policy & drift guard (no DB dependency)
#
# Checks:
#   1) Banned extensions: pgsodium + 6+1 retired zero-ref extensions
#      (pg_graphql, pg_net, pgmemento, jsquery, omni_csv, pg_mockable, pg_jsonschema)
#   2) pgaudit policy: ALLOWED as an extension, BUT pgaudit.log MUST NOT include
#      full-capture modes (`all`, `read`, `write`).
#   3) pg_idkit placement: MUST be declared in pg_databases[].extensions with schema: ext.
#   4) safeupdate placement: MUST be installed in pg_extensions and MUST NOT be in
#      global pg_libs (only session_preload_libraries on authenticator_* roles).
#   5) Single-source sync: infra/pigsty.yml and infra/pigsty.yml.tpl match identically
#      on extension declarations.
#   6) Legacy file guard: db/init/01-extensions.sql must not exist or be referenced.
#   7) Role hygiene: legacy roles (role_guest, editor, viewer, role_super_admin) banned.
#
# Usage: bash scripts/check-extensions.sh [inventory_override.yml]
# =============================================================================
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_DIR"

TARGET_OVERRIDE="${1:-}"
PY_CMD="python3"
command -v python3 >/dev/null 2>&1 || PY_CMD="python"

"$PY_CMD" - "$TARGET_OVERRIDE" <<'PY'
import glob
import os
import re
import sys

try:
    import yaml
except ImportError:
    sys.exit("ERROR: PyYAML is required (pip install pyyaml)")

override = sys.argv[1] if len(sys.argv) > 1 and sys.argv[1] else None
INVENTORY_FILES = (override,) if override else ("infra/pigsty.yml.tpl", "infra/pigsty.yml")

BANNED_EXTENSIONS = {
    "pgsodium",
    "pg_graphql",
    "pg_net",
    "pgmemento",
    "jsquery",
    "omni_csv",
    "pg_mockable",
    "pg_jsonschema",
}
BANNED_PGAUDIT_MODES = {"all", "read", "write"}
BANNED_ROLES = {"role_guest", "editor", "role_editor", "viewer", "role_super_admin"}

errors = []
declared_by_file = {}
all_declared = set()

for path in INVENTORY_FILES:
    if not os.path.exists(path):
        errors.append(f"Missing inventory file: {path}")
        continue
    with open(path, encoding="utf-8") as fh:
        data = yaml.safe_load(fh) or {}

    all_vars = ((data.get("all") or {}).get("vars")) or {}
    children = ((data.get("all") or {}).get("children")) or {}

    file_exts = set()
    pkg_exts = set()
    db_exts = {}
    roles_found = set()

    for child in children.values():
        vars_ = (child or {}).get("vars") or {}
        for ext in vars_.get("pg_extensions") or []:
            name = str(ext).strip()
            pkg_exts.add(name)
            file_exts.add(name)
        for db in vars_.get("pg_databases") or []:
            for e in db.get("extensions") or []:
                if isinstance(e, dict):
                    name = str(e["name"]).strip()
                    db_exts[name] = e.get("schema")
                else:
                    name = str(e).strip()
                    db_exts[name] = None
                file_exts.add(name)
        for u in vars_.get("pg_users") or []:
            if isinstance(u, dict) and u.get("name"):
                roles_found.add(str(u["name"]).strip())

    declared_by_file[path] = file_exts
    all_declared |= file_exts

    # 1) Banned extensions
    for banned in sorted(BANNED_EXTENSIONS & file_exts):
        errors.append(f"{path}: banned extension '{banned}' must be removed")

    # 2) pgaudit.log restricted mode check
    pg_params = all_vars.get("pg_parameters") or {}
    pgaudit_log = str(pg_params.get("pgaudit.log", "")).strip()
    if "pgaudit" in file_exts:
        if not pgaudit_log:
            errors.append(f"{path}: pgaudit is declared but pg_parameters['pgaudit.log'] is missing")
        else:
            modes = {tok.strip().lower().lstrip("-+") for tok in re.split(r"[\s,]+", pgaudit_log) if tok.strip()}
            bad_modes = sorted(modes & BANNED_PGAUDIT_MODES)
            if bad_modes:
                errors.append(
                    f"{path}: forbidden full-capture pgaudit.log mode(s) {bad_modes} "
                    f"(got '{pgaudit_log}'; allowed e.g. 'ddl, role')"
                )

    # 3) pg_idkit must be pre-created in schema ext
    if "pg_idkit" not in db_exts:
        errors.append(f"{path}: pg_idkit must be declared in pg_databases[].extensions")
    elif db_exts.get("pg_idkit") != "ext":
        errors.append(f"{path}: pg_idkit must specify schema: ext (got '{db_exts.get('pg_idkit')}')")

    # 4) safeupdate installed, NOT in global pg_libs
    pg_libs_raw = str(all_vars.get("pg_libs", ""))
    pg_libs = {tok.strip() for tok in pg_libs_raw.split(",") if tok.strip()}
    if "safeupdate" not in pkg_exts:
        errors.append(f"{path}: safeupdate must be listed in pg_extensions for API session preload")
    if "safeupdate" in pg_libs:
        errors.append(f"{path}: safeupdate must NOT be in global pg_libs (use authenticator_* session_preload_libraries)")

    # 7) Legacy roles banned
    for role in sorted(BANNED_ROLES & roles_found):
        errors.append(f"{path}: retired legacy role '{role}' must be removed")

# 5) Single-source sync check
if not override and len(INVENTORY_FILES) == 2:
    tpl_set = declared_by_file.get("infra/pigsty.yml.tpl", set())
    yml_set = declared_by_file.get("infra/pigsty.yml", set())
    if tpl_set != yml_set:
        only_tpl = sorted(tpl_set - yml_set)
        only_yml = sorted(yml_set - tpl_set)
        errors.append(f"Drift between pigsty.yml.tpl and pigsty.yml (only tpl: {only_tpl}, only yml: {only_yml})")

# 6) Legacy 01-extensions.sql guard
if not override:
    if os.path.exists("db/init/01-extensions.sql"):
        errors.append("db/init/01-extensions.sql must remain removed")
    for f in sorted(glob.glob("scripts/*.sh")):
        if os.path.basename(f) == "check-extensions.sh":
            continue
        with open(f, encoding="utf-8", errors="ignore") as fh:
            if "01-extensions" in fh.read():
                errors.append(f"{f} still references db/init/01-extensions.sql")

if errors:
    print("FAIL: Extension policy check failed:")
    for e in errors:
        print("  -", e)
    sys.exit(1)

print(f"OK: Extension policy check passed ({len(all_declared)} declared extensions)")
print("    Extensions: " + ", ".join(sorted(all_declared)))
PY
