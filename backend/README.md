# 自托管同步

在自己的 Cloudflare 账户创建 D1 数据库，将 wrangler.example.jsonc 复制为 wrangler.jsonc，再填写 D1 数据库标识。按编号应用 migrations 中的 SQL，部署 Worker 后即可用 /health 检查数据库绑定与协议。

从发布的 Windows 或 Android 应用进入「设置 → 设备同步」，按 [自托管连接说明](self-host-connect.md) 配置首台设备。其他设备可通过配对码、二维码或配对链接加入。服务端和客户端均使用同步协议 3。

管理员也可通过本机 `bootstrap.json` 导入预先配置的设备凭据。

```json
{
  "workspace_id": "my-workspace",
  "device_id": "my-first-device",
  "endpoint": "https://your-worker.workers.dev",
  "token": "替换为32字节随机令牌"
}
```

Windows 把 bootstrap.json 放在开源版的应用支持目录。Android 放在开源版的外部应用数据文件目录。应用导入成功后将凭据存入系统安全存储，并删除引导文件。

示例配置使用主库。若启用独立历史归档，可另建 D1，应用 archive_store.sql 后以 ARCHIVE_DB_1 绑定，并配置定时触发器。
