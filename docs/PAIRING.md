# Pairing

## Flow

1. Agent 启动时生成随机 8 位配对码，有效期 10 分钟。
2. 终端输出 `ccswitchremote://pair?baseURL=...&code=...` 及其二维码。
3. iPhone 用 AVFoundation 扫码，或手动填写 URL/Code，并提交设备名称。
4. Agent 常量时间比较配对码，生成 32 字节安全随机 Token。
5. iPhone 将 Token 保存到 `kSecClassGenericPassword` Keychain，属性为 `AfterFirstUnlockThisDeviceOnly`。
6. Mac 只持久化 Token 的 SHA-256 哈希、设备 ID、名称和时间戳，并在首次成功后关闭该配对码。
7. iPhone 会为一次连接生成稳定的 `attemptId`；若响应丢失、解码失败或钥匙串写入失败，同一 Agent 进程内的同一次重试可在 10 分钟内取回原响应，不会重复创建设备。重放前会重新核验对应授权和 Token 哈希；授权已撤销时只返回 401，不会重放失效 Token。
8. 后续请求使用 Bearer Token；每次成功认证更新 `lastSeen`。

## State

默认设备文件：`~/.cc-switch/remote-agent.json`，Unix 权限强制为 `0600`。可用 `--state-path` 指定隔离位置。

查看和撤销设备：

```bash
curl -H "Authorization: Bearer $CCSWITCH_REMOTE_TOKEN" \
  http://127.0.0.1:17890/api/v1/devices

curl -X DELETE -H "Authorization: Bearer $CCSWITCH_REMOTE_TOKEN" \
  http://127.0.0.1:17890/api/v1/devices/<device-id>

# 原子撤销其他全部授权，只保留当前请求者
curl -X DELETE -H "Authorization: Bearer $CCSWITCH_REMOTE_TOKEN" \
  http://127.0.0.1:17890/api/v1/devices/others

# 明确撤销当前请求者；成功后该 Token 立即失效
curl -X DELETE -H "Authorization: Bearer $CCSWITCH_REMOTE_TOKEN" \
  http://127.0.0.1:17890/api/v1/devices/current
```

设备列表中的 `isCurrent` 由 Agent 根据当前 Bearer Token 精确计算，不使用设备名称或最近时间猜测。普通 `DELETE /devices/{id}` 仍拒绝误删当前请求者；只有明确的 `/devices/current` 才能自撤销。iOS 的“撤销此设备并移除 Mac”会先确认远端撤销成功，再删除本机钥匙串凭据；若 204 在传输途中丢失，下一次尝试得到 401 也能证明远端授权已不存在，并安全清理本机失效凭据。“仅从此 iPhone 移除”会保留远端授权，因此只应用于 Mac 暂时不可达的恢复场景。

首页的“已配对设备”统计未撤销授权，不是在线设备或 Tailscale 节点。重新安装、清除数据、使用 Simulator 或重新配对都可能增加记录；可在设置的设备管理中逐条撤销，或原子地仅保留当前设备。`lastSeen` 只是最近一次认证请求时间，不是在线状态。

## QR Troubleshooting

- 扫码后 URL 不可访问：通过 `--public-base-url` 写入 iPhone 实际可达的 LAN/VPN/HTTPS 地址。
- 离家访问：使用 `--access-mode tailscale`，Agent 会把 MagicDNS HTTPS 地址自动写入二维码；不要继续使用旧的 `192.168.x.x` URL。
- 代码过期：重启 Agent，或从已认证客户端调用 `/api/v1/pairing/rotate`。
- 登录自启模式需要新配对码时，运行 `./scripts/refresh_pairing_code.sh`。脚本只显示本次启动产生的二维码，避免误扫追加日志中的历史码。
- Agent 会在原有效期内接受最近两轮启动码，避免 `launchd` 短暂重启让刚显示的二维码立即失效；成功配对后这些码会关闭。仅在同一 Agent 进程、10 分钟缓存窗口内且原授权仍有效时，同一 `attemptId` 的恢复性重试才能取回原响应；Agent 重启后该内存缓存不会恢复。
- Agent 只有在监听端口成功绑定后才生成并打印二维码；端口冲突的失败实例不会再产生看似最新、实际不可用的配对码。
- Camera 被拒绝：在 iOS Settings 开启相机权限，或手动输入终端中的 Server 与 Code。
