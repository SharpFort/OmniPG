# refactor/cicd-v2 进度

## ✅ 已完成

### Step 1: 创建 gateway/ 目录并移动文件
- [x] docker-compose.yml → gateway/
- [x] apisix/ → gateway/
- [x] postgrest/ → gateway/

### Step 2: 移动 deploy/ 到 infra/
- [x] pigsty.yml → infra/
- [x] pg_hba.conf → infra/
- [x] pgbouncer.ini → infra/
- [x] redis.conf → infra/
- [x] userlist.txt → infra/
- [x] postgresql.conf → infra/
- [x] 删除空 deploy/ 目录

### Step 3: 退役并清理 syncer/
- [x] `syncer/` 已随 Logto 替代 Casdoor 架构退役移除（不再维护 PolicySyncer）
- [x] `infra/redis.conf`、`infra/postgresql.conf` 已在 Pigsty v4.7.0 + PG19 单源化收口中移除

## ⏳ 待做

### Step 4: 从 Pigsty 官方获取最新配置
- [x] 已统一收敛至 `infra/pigsty.yml.tpl`（Pigsty v4.7.0 + PG19 + OpenBao + 3-plane 10 角色）
- [x] `infra/pigsty.yml` 由 `scripts/render-config.sh development` 确定性生成

### Step 5: 更新 Makefile 和脚本路径
- [ ] Makefile 中的 docker-compose.yml 路径
- [ ] deploy-gateway.sh 中的路径
- [ ] start.sh / stop.sh 中的路径
- [ ] setup_apisix.sh 中的路径

### Step 6: 更新 .gitignore
- [ ] 如有需要添加新的忽略规则

### Step 7: 创建新脚本
- [ ] scripts/deploy-infra.sh
- [ ] scripts/deploy-all.sh
- [ ] scripts/migrate.sh
