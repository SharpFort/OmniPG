# OmniPG 开发环境 — 一键启动/停止指南

> **适用项目：** 零后端代码统一权限管理系统  
> **更新日期：** 2026-12-28
> **位置：** `scripts/`

---

## 一、脚本说明

| 脚本 | 用途 | 执行方式 |
|:---|:---|:---|
| `start.sh` | 一键启动整个开发环境 | `cd scripts && ./start.sh` |
| `stop.sh` | 一键停止 Docker Compose + 可选停止核心服务 | `cd scripts && ./stop.sh` |
| `render-config.sh` | 渲染运行时配置（.env / pigsty.yml / userlist.txt 三处一致；CI Secrets 展开 `${VAR}` 占位符，残留令牌 fail-closed） | `bash scripts/render-config.sh <environment>` |

---

## 二、快速启动

### 前提条件

1. **WSL2 Ubuntu 26.04** 已安装
2. **Pigsty v4.7.0** 已部署（首次部署见下文）
3. **Docker Desktop WSL2 集成** 已启用（可选，用于 Docker Compose 服务）

### 一键启动

```bash
cd ~/OmniPG/scripts   # 或 cd /mnt/e/Projects/OmniPG/scripts
./start.sh
```

启动脚本会自动：
1. 启动 PostgreSQL 19 (19.0) + pgBouncer（可选）
2. 启动 etcd（如启用）
3. 启动 Grafana（确保 `>= 13.4.1` 并禁用 `[feature_toggles] sqlExpressions = false` 防护 `CVE-2026-142621`）
4. 检查并启动 Docker
5. 启动 Docker Compose 服务（APISIX 3.21.0 / PostgREST v18.0 / Logto 1.47.0 / Swagger UI v5.36.0 / etcd v3.6.18）
6. 验证所有服务健康状态

---

## 三、一键停止

```bash
./stop.sh
```

---

## 四、首次部署（全新环境）

如果是首次从零开始部署，按以下顺序执行：

### 1. 准备 WSL2

```bash
# 更新系统
sudo apt update && sudo apt upgrade -y

# 确保 systemd 已启用
cat /etc/wsl.conf
# 应有 [boot] systemd=true
```

### 2. 安装 Pigsty

```bash
# 下载 Pigsty
curl -fsSL https://pigsty.cc/get | bash -s v4.7.0

cd ~/pigsty

# 配置
./configure -i $(hostname -I | awk '{print $1}') -n -s

# 编辑 pigsty.yml 启用模块
vim pigsty.yml

# 部署所有模块
./deploy.yml
```

### 3. 部署 etcd（如未包含在 deploy.yml）

```bash
cd ~/pigsty
./etcd.yml
```

### 4. 配置 PostgreSQL（权威通道为 Pigsty `infra/pigsty.yml.tpl`）

```bash
# 创建用户和数据库（生产凭据由 OpenBao 注入，切勿使用默认口令）
su - postgres -c "psql -c \"CREATE USER app_owner WITH PASSWORD '<FROM_OPENBAO_DB_PASSWORD>' CREATEDB;\""
su - postgres -c "psql -c \"CREATE USER authenticator_public WITH NOINHERIT LOGIN PASSWORD '<FROM_OPENBAO_AUTH_PUBLIC_PASS>';\""

su - postgres -c "psql -c \"CREATE ROLE web_anon NOLOGIN;\""
su - postgres -c "psql -c \"CREATE DATABASE app_db OWNER app_owner;\""

# 安装扩展（权威 = Pigsty infra/pigsty.yml.tpl；pgsodium/pg_net 已退役）
su - postgres -c "psql -d app_db -c \"CREATE SCHEMA IF NOT EXISTS ext; CREATE EXTENSION IF NOT EXISTS pgcrypto SCHEMA ext; CREATE EXTENSION IF NOT EXISTS pgtap SCHEMA ext;\""

# 重启
systemctl restart postgresql@19-main
```

### 5. 配置 pgBouncer（可选，3-plane 下 PostgREST 直连 PG 5432）

```bash
sudo mkdir -p /etc/pgbouncer
sudo tee /etc/pgbouncer/pgbouncer.ini > /dev/null <<EOF
[databases]
app_db = host=127.0.0.1 port=5432 dbname=app_db

[pgbouncer]
listen_addr = 0.0.0.0
listen_port = 6432
auth_type = scram-sha-256
auth_file = /etc/pgbouncer/userlist.txt
pool_mode = transaction
max_client_conn = 100
default_pool_size = 20
EOF

# 使用 scripts/pgbouncer-userlist-scram.sh 从 pg_authid 生成 SCRAM verifier（禁止明文口令）
sudo -u postgres ./scripts/pgbouncer-userlist-scram.sh app_owner,logto \
  | sudo tee /etc/pgbouncer/userlist.txt > /dev/null

sudo chown postgres:postgres /etc/pgbouncer/*
sudo chmod 640 /etc/pgbouncer/userlist.txt
```

### 6. 启动 pgBouncer

```bash
sudo -u postgres /usr/sbin/pgbouncer /etc/pgbouncer/pgbouncer.ini &
```

### 7. 启用 Docker Desktop WSL2 集成

在 Windows 端：
1. 打开 Docker Desktop
2. Settings → Resources → WSL Integration
3. 勾选 "Ubuntu-26.04"
4. Apply & Restart

### 8. 验证

```bash
# 测试 PG（使用环境或 OpenBao 渲染的 DB_PASSWORD）
PGPASSWORD="<FROM_OPENBAO_DB_PASSWORD>" psql -h 127.0.0.1 -U app_owner -d app_db -c "SELECT 1"

# 测试 pgBouncer
PGPASSWORD="<FROM_OPENBAO_DB_PASSWORD>" psql -h 127.0.0.1 -p 6432 -U app_owner -d app_db -c "SELECT 1"

# 测试 Redis
redis-cli ping

# 测试 etcd
curl -sk https://127.0.0.1:2379/health

# 测试 Grafana
curl -s http://localhost:3000/api/health
```

---

## 五、服务端口速查

| 端口 | 组件 | 访问地址 |
|:---|:---|:---|
| 5432 | PostgreSQL | `psql -h localhost -U app_owner -d app_db` |
| 6432 | pgBouncer | `psql -h localhost -p 6432 -U app_owner -d app_db` |
| 6379 | Redis | `redis-cli -h localhost ping` |
| 2379 | etcd | `curl -k https://localhost:2379/health` |
| 3000 | Grafana (`>= 13.4.1`) | http://localhost:3000 (凭据由 OpenBao 注入) |
| 8428 | VictoriaMetrics (`v1.159.0`) | http://localhost:8428 |
| 9428 | VictoriaLogs (`v1.57.0`) | http://localhost:9428 |
| 9080 | APISIX 3.21.0 数据面 (Docker) | http://localhost:9080（唯一对外端口） |
| 9180 | APISIX Admin + Dashboard (Docker, dev-only) | http://localhost:9180/ui（仅本机回环） |
| 7085 | APISIX Status API (Docker) | http://localhost:7085/status（仅本机回环） |
| 3100 | PostgREST v18.0 (Docker, dev-only) | http://localhost:3100（仅本机回环） |
| 3001 | Logto 1.47.0 (Docker) | http://localhost:3001 (Console 3002) |
| 8082 | Swagger UI v5.36.0 (Docker, dev-only) | http://localhost:8082 |

---

## 六、常见问题

### Redis 无法启动

```bash
# 检查端口占用
ss -tlnp | grep 6379
# 清理
sudo fuser -k 6379/tcp 2>/dev/null
sudo systemctl start redis-server
```

### pgBouncer 连接失败

```bash
# 重启 pgBouncer
pkill pgbouncer
sudo -u postgres /usr/sbin/pgbouncer /etc/pgbouncer/pgbouncer.ini &
```

### PostgreSQL TCP 连接超时

```bash
# 确保 listen_addresses 包含 localhost
grep listen_addresses /etc/postgresql/19/main/postgresql.conf
# 确保 pg_hba.conf 允许本地 TCP 连接
grep -v '^#' /etc/postgresql/19/main/pg_hba.conf | grep -v '^$'
```

### Docker 不可用

在 Docker Desktop Settings 中启用 WSL2 Integration for Ubuntu-26.04

---

## 七、目录结构

```
OmniPG/
├── scripts/
│   ├── start.sh          # 一键启动
│   ├── stop.sh           # 一键停止
│   └── README.md         # 本文档
├── docs/                 # 文档
├── db/                   # 数据库脚本
├── gateway/              # 网关代码 (Docker + APISIX + PostgREST + Logto)
│   ├── docker-compose.yml
│   ├── docker-compose.prod.yml
│   ├── apisix/
│   └── postgrest/
├── infra/                # Pigsty 基础设施配置
│   ├── pigsty.yml.tpl
│   ├── pigsty.yml
│   ├── pg_hba.conf
│   ├── pgbouncer.ini
│   └── userlist.txt.tpl
└── .env.example          # 环境变量模板
```