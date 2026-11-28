# 自托管同步

在自己的 Cloudflare 账户创建 D1 数据库，将 wrangler.example.jsonc 复制为 wrangler.jsonc，再填写 D1 数据库标识。按编号应用 migrations 中的 SQL，部署 Worker 后即可用 /health 检查数据库绑定与协议。

首台设备需要工作区与设备记录。生成随机设备标识及 32 字节的随机令牌。在 workspaces 中创建工作区，并在 devices 中添加设备，token_sha256 仅填写令牌的 SHA256。也可先查看 migrations/0001.sql 的表定义。给设备准备下方格式的本机 bootstrap.json，将 endpoint 设置为你自己的 Worker。请私下保存原令牌。

```json
{
  "workspace_id": "my-workspace",
  "device_id": "my-first-device",
  "endpoint": "https://your-worker.workers.dev",
  "token": "替换为32字节随机令牌"
}
```

Windows 把 bootstrap.json 放在开源版的应用支持目录。Android 放在开源版的外部应用数据文件目录。应用导入成功后将它存入系统安全存储，并删除引导文件。其余设备可使用已连接设备生成的配对码。服务端和客户端均使用同步协议 3。

示例配置使用主库。若启用独立历史归档，可另建 D1，应用 archive_store.sql 后以 ARCHIVE_DB_1 绑定，并配置定时触发器。
