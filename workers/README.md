# night-reader-sync 同步服务

**Night-Reader** 的跨设备账号同步服务（参考 `kiseding/koyze-music/workers` 架构）。**Cloudflare Workers** 与 **普通服务器 / NAS / Docker** 共用同一套 TypeScript 代码、路由协议与 SQL 迁移。

## 方式一：Cloudflare Workers 部署（免费套餐可用）

### 1. 手动首次部署

```bash
cd workers
npm install
npx wrangler d1 create night-reader-sync
npx wrangler kv namespace create CACHE
# 将返回的 database_id 与 kv id 填入 wrangler.toml（或配置到 GitHub Secrets）
npx wrangler d1 migrations apply night-reader-sync --remote
npx wrangler secret put ADMIN_USERNAME
npx wrangler secret put ADMIN_PASSWORD
# 如需允许客户端公开注册：
# printf 'true' | npx wrangler secret put ALLOW_REGISTRATION
npm run deploy
```

> **本地书原文件同步（可选 R2）**：未绑定 R2 时，≤ 20 MiB 的本地书自动存入 KV；如需同步更大的 EPUB / 漫画包，可执行 `npx wrangler r2 bucket create night-reader-blobs` 并在 `wrangler.toml` 中取消 `[[r2_buckets]]` 注释。

### 2. GitHub Actions 自动部署

已内置 `.github/workflows/deploy-workers.yml`，推送 `main` 分支且改动 `workers/` 或手动触发 **Deploy Workers Sync API** 即可自动完成类型检查、Vitest 测试、D1 迁移、部署与登录冒烟验证。需在仓库 Secrets 中配置：

| Secret | 说明 |
| --- | --- |
| `CLOUDFLARE_API_TOKEN` | Cloudflare Workers / D1 / KV 编辑权限 Token |
| `CLOUDFLARE_ACCOUNT_ID` | Cloudflare Account ID |
| `D1_DATABASE_ID` | D1 数据库 ID |
| `KV_NAMESPACE_ID` | KV 命名空间 ID |
| `ADMIN_USERNAME` | 管理员用户名（3–32 位） |
| `ADMIN_PASSWORD` | 管理员密码（6–128 位） |
| `ALLOW_REGISTRATION` | （可选）`true` / `false`，默认 `false` |

## 方式二：Docker Compose / 自建服务器部署

```bash
cd workers
cp -n .env.example .env
# 编辑 .env 设置 ADMIN_USERNAME、ADMIN_PASSWORD、ALLOW_REGISTRATION
docker compose up -d --build
curl http://127.0.0.1:8787/api/health
```

- **局域网**：将 `.env` 中 `BIND_IP` 设为宿主机局域网 IP（如 `192.168.1.10`），App 中切换 `HTTP` 并填写 `192.168.1.10:8787`。
- **公网反代**：保持 `BIND_IP=127.0.0.1`，通过 Caddy / Nginx 配置 HTTPS 反代，App 中保持 `HTTPS` 并填写域名（末尾无需 `/api`）。

## App 对接路径

打开 Night-Reader → **我的 → 备份与同步 → 同步服务器**，填写地址（例如 `night-reader-sync.<your-subdomain>.workers.dev`），点击「测试连接」并登录即可开启跨设备同步。

## 接口一览

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/api/health` | 健康检查 |
| GET | `/api/ping` | 轻量连通探测 |
| GET | `/api/version` | 构建版本 |
| POST | `/api/user/login` | 登录 → `{ token, username, role }` |
| POST | `/api/user/register` | 注册（受 `ALLOW_REGISTRATION` 控制） |
| GET / POST | `/api/user/auth/verify` | 校验 Bearer Token |
| POST | `/api/user/password` | 修改密码 |
| GET / POST / DELETE | `/api/admin/users` | 管理员用户管理 |
| GET | `/api/sync/account-status` | 查询账号已同步文件列表与存储后端 |
| HEAD / GET / PUT / DELETE | `/api/sync/files/:name` | ETag 乐观锁同步数据读写（412 冲突检测） |
| GET / PUT / DELETE | `/api/sync/blobs/:name` | 本地书二进制原文件同步（R2 / 磁盘 / KV 回退） |
