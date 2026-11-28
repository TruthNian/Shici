# 从已安装的拾词连接自托管同步

先按 [Worker 配置说明](README.md) 初始化 D1，应用迁移并部署 Worker。用 `/health` 检查地址和协议版本。

## 连接首台设备

1. 在拾词的「设置 → 设备同步」打开「连接首台设备」，复制对话框里的设备 ID。
2. 在服务管理员的电脑生成一个 32 字节随机令牌，计算**令牌文本**的 SHA-256。可以用下面的 Node.js 命令。原令牌留给该设备，D1 只写入摘要。

   ```sh
   node -e "const c=require('node:crypto');const t=c.randomBytes(32).toString('hex');console.log('token',t);console.log('sha256',c.createHash('sha256').update(t).digest('hex'))"
   ```

3. 在自托管 D1 中建立工作区和设备记录。用步骤 1 的设备 ID 和步骤 2 的摘要替换占位符。

   ```sql
   INSERT INTO workspaces (workspace_id, generation_id, updated_at)
   VALUES ('my-workspace', 'initial', CURRENT_TIMESTAMP);

   INSERT INTO devices (device_id, workspace_id, name, token_sha256, created_at)
   VALUES ('DEVICE_ID', 'my-workspace', '我的首台设备', 'TOKEN_SHA256', CURRENT_TIMESTAMP);
   ```

4. 填入 Worker 的 HTTPS 地址和原令牌，点「验证并连接」。应用从指定服务验证设备后，将凭据写入系统安全存储。

## 添加其他设备

已连接设备在「设备同步」选「添加另一设备」。二维码和复制的链接均包含服务地址和一次性配对码。扫描后打开拾词链接，或把链接粘贴到另一台设备的「输入配对码」。手动配对可分别填入 HTTPS 地址和配对码。点「配对」前核对对话框显示的地址。

每份本地学习记录的同步游标属于最初连接的服务。重连这份记录时使用原服务地址。迁移到不同服务需要迁移对应的云端工作区和数据。
