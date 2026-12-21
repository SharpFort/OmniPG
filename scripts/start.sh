#!/bin/bash
# =============================================================================
# OmniPG 一键启动脚本
# 用途：拉起完整的 OmniPG 开发环境
# 执行：在 WSL2 Ubuntu 26.04 中运行 ./start.sh
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info() { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }
log_step() { echo -e "${BLUE}[STEP]${NC} $*"; }

echo "=========================================="
echo "  OmniPG 开发环境一键启动"
echo "=========================================="
echo ""

# -----------------------------------
# Step 1: 启动核心基础设施 (Pigsty)
# -----------------------------------
log_step "1/5 启动核心基础设施..."

PG_VERSION="${PG_VERSION:-19}"
# PostgreSQL (prefer Patroni or systemd unit for configured PG_VERSION)
if systemctl list-unit-files patroni.service >/dev/null 2>&1 && systemctl is-active --quiet patroni; then
    log_info "PostgreSQL (Patroni) 已在运行"
elif ! systemctl is-active --quiet "postgresql@${PG_VERSION}-main"; then
    if ! pg_ctlcluster "${PG_VERSION}" main start 2>/dev/null; then
        systemctl start "postgresql@${PG_VERSION}-main" || { log_error "PostgreSQL 启动失败"; exit 1; }
    fi
    sleep 2
    log_info "PostgreSQL 已启动"
else
    log_info "PostgreSQL 已在运行"
fi

# pgBouncer (Pigsty 内置)——启动后验证存活（批次2d前置：原 sleep 2 后无条件报成功）
if ! pgrep -x pgbouncer > /dev/null; then
    if sudo -u postgres /usr/sbin/pgbouncer -d /etc/pgbouncer/pgbouncer.ini 2>/dev/null; then
        sleep 1
        if pgrep -x pgbouncer > /dev/null; then
            log_info "pgBouncer 已启动 (端口 6432)"
        else
            log_error "pgBouncer 启动后未存活（检查 /etc/pgbouncer/pgbouncer.ini 与端口占用）"
            exit 1
        fi
    else
        log_error "pgBouncer 启动命令失败（检查 /etc/pgbouncer/pgbouncer.ini）"
        exit 1
    fi
else
    log_info "pgBouncer 已在运行"
fi

# Redis (optional; disabled by default)
if [ "${ENABLE_REDIS:-0}" = "1" ]; then
    if ! systemctl is-active --quiet redis-server; then
        systemctl start redis-server || { log_error "Redis 启动失败"; exit 1; }
        sleep 1
        log_info "Redis 已启动"
    else
        log_info "Redis 已在运行"
    fi
fi

# etcd
if ! systemctl is-active --quiet etcd; then
    systemctl start etcd || { log_error "etcd 启动失败"; exit 1; }
    sleep 1
    log_info "etcd 已启动"
else
    log_info "etcd 已在运行"
fi

# Grafana（辅助服务：失败不阻断启动，Step 4 验证会显红）
if ! systemctl is-active --quiet grafana-server; then
    if systemctl start grafana-server; then
        sleep 2
        log_info "Grafana 已启动 (端口 3000)"
    else
        log_error "Grafana 启动失败（不阻断，Step 4 将显红）"
    fi
else
    log_info "Grafana 已在运行"
fi

# -----------------------------------
# Step 2: 启动 Docker (如果可用)
# -----------------------------------
log_step "2/5 检查 Docker..."
if command -v docker &>/dev/null; then
    if ! systemctl is-active --quiet docker 2>/dev/null; then
        log_info "Docker 已安装但未作为服务运行 (Docker Desktop 模式)"
    else
        log_info "Docker 已在运行"
    fi
else
    log_warn "Docker 未安装，请先启用 Docker Desktop WSL2 集成"
fi

# -----------------------------------
# Step 3: 启动 Docker Compose 服务
# -----------------------------------
log_step "3/5 启动 Docker Compose 服务..."
if command -v docker &>/dev/null; then
    cd "$PROJECT_DIR/gateway"
    docker compose up -d 2>/dev/null && log_info "Docker Compose 服务已启动" || log_warn "Docker Compose 启动失败 (可能配置文件未更新)"
else
    log_warn "跳过 Docker Compose (Docker 不可用)"
fi

# -----------------------------------
# Step 4: 验证所有服务
# -----------------------------------
log_step "4/5 验证服务状态..."
ERRORS=0

# 凭据从渲染产物读取（批次2d前置：原 PGPASSWORD=admin@password 明文硬编码两处；
# 输出信息中的密码同步脱敏）
GW_ENV="$PROJECT_DIR/gateway/.env"
env_val() { [ -f "$GW_ENV" ] || return 0; grep -m1 -E "^$1=" "$GW_ENV" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '\r' || true; }
DB_PASSWORD="${DB_PASSWORD:-$(env_val DB_PASSWORD)}"
if [ -z "$DB_PASSWORD" ]; then
    log_error "缺少 DB_PASSWORD（环境变量或 gateway/.env）"
    exit 1
fi

# PostgreSQL
if PGPASSWORD="$DB_PASSWORD" psql -h 127.0.0.1 -U app_owner -d app_db -c "SELECT 1" &>/dev/null; then
    log_info "PostgreSQL: 连接成功"
else
    log_error "PostgreSQL: 连接失败"
    ERRORS=$((ERRORS+1))   # 不可用 ((ERRORS++))：变量为 0 时算术命令返回 1，set -e 中止（批次2d前置）
fi

# pgBouncer
if PGPASSWORD="$DB_PASSWORD" psql -h 127.0.0.1 -p 6432 -U app_owner -d app_db -c "SELECT 1" &>/dev/null; then
    log_info "pgBouncer: 连接成功"
else
    log_error "pgBouncer: 连接失败"
    ERRORS=$((ERRORS+1))
fi

# Redis (optional; disabled by default)
if [ "${ENABLE_REDIS:-0}" = "1" ]; then
    if redis-cli ping | grep -q PONG; then
        log_info "Redis: PONG"
    else
        log_error "Redis: 无响应"
        ERRORS=$((ERRORS+1))
    fi
fi

# etcd
if curl -sk https://127.0.0.1:2379/health 2>/dev/null | grep -q "true\|ok\|healthy"; then
    log_info "etcd: healthy"
else
    log_warn "etcd: 可能需要检查"
fi

# Grafana
if curl -s http://localhost:3000/api/health 2>/dev/null | grep -q "ok"; then
    log_info "Grafana: healthy (端口 3000)"
else
    log_error "Grafana: unhealthy"
    ERRORS=$((ERRORS+1))
fi

# -----------------------------------
# Step 5: 输出访问信息
# -----------------------------------
echo ""
echo "=========================================="
echo "  服务访问地址"
echo "=========================================="
echo ""
echo "  PostgreSQL:      localhost:5432 (app_owner，密码见 gateway/.env)"
echo "  pgBouncer:       localhost:6432 (Pigsty 内置)"
echo "  Redis:           localhost:6379"
echo "  etcd:            https://localhost:2379"
echo "  Grafana:         http://localhost:3000 (admin/pigsty)"
echo "  VictoriaMetrics: http://localhost:8428"
echo "  Nginx:           http://localhost:80"
echo ""
echo "  Docker Compose 服务:"
echo "    APISIX:        http://localhost:9080 (唯一对外入口)"
echo "    APISIX Admin:  http://localhost:9180 (内置 Dashboard: http://localhost:9180/ui；仅内网管理)"
echo "    PostgREST:     http://localhost:3001"
echo "    Logto:         http://localhost:3001 (Console: http://localhost:3002)"
echo "    Swagger UI:    http://localhost:8082"
echo ""
echo "=========================================="

if [ $ERRORS -gt 0 ]; then
    log_warn "有 $ERRORS 个服务验证失败，请检查日志"
    exit 1
else
    log_info "所有服务验证通过！"
    exit 0
fi
