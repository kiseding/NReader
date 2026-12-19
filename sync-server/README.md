# Night-Reader 云同步服务（参考 koyze-music 架构）

轻量级、零外部依赖的跨设备账号同步服务，使用 Node.js 24 内置 SQLite 存储，支持 Docker Compose 一键部署。

## 快速部署（Docker Compose）

```bash
cd sync-server
cp .env.example .env
# 编辑 .env 设置 ADMIN_USERNAME / ADMIN_PASSWORD / ALLOW_REGISTRATION
docker compose up -d --build
curl http://127.0.0.1:8787/api/health
```

## App 端配置

打开 Night-Reader → **我的 → 备份与同步 → 同步服务器**：
- 局域网 Docker：切换 `HTTP`，填写 `192.168.x.x:8787`
- 公网 HTTPS 反代：保持 `HTTPS`，填写 `sync.example.com`（末尾无需 `/api`）

登录或注册账号后，即可跨设备同步书架、阅读进度、书签、划线标注、阅读统计、书源、替换规则、设置及本地书原文件。

## 接口一览

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/api/health` | 健康检查 |
| GET | `/api/ping` | 连通性探测 |
| POST | `/api/user/login` | 账号登录（返回 Bearer JWT） |
| POST | `/api/user/register` | 账号注册 |
| GET | `/api/user/auth/verify` | 校验登录凭证 |
| POST | `/api/user/password` | 修改密码 |
| GET / HEAD / PUT / DELETE | `/api/sync/files/:name` | ETag 乐观锁同步数据读写 |
| GET / PUT / DELETE | `/api/sync/blobs/:name` | 本地书二进制原文件同步 |
