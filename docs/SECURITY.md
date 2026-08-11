# Security

## Defaults

- Agent 默认允许 loopback、RFC1918、link-local、IPv6 ULA 和 `100.64.0.0/10` VPN/CGNAT 来源。
- 所有控制接口使用 Bearer Token；只有 `/healthz`、pairing status 和首次 pair 是公开路由。
- 配对码短时有效且首次成功后立即关闭；同一次 `attemptId` 仅可在同一 Agent 进程的 10 分钟窗口内、且对应授权和 Token 哈希仍有效时幂等取回原响应，长期 Token 使用 32 字节 CSPRNG。
- iOS 不保存 CC Switch Provider 凭据；Mac 仅保存 Token 哈希。
- 状态文件权限为 `0600`，iOS Token 使用设备绑定 Keychain。
- 可选 Face ID 在冷启动和从后台恢复时锁定界面。

## Network Guidance

默认 HTTP 只用于可信局域网或已加密 VPN。HTTP 上的 Bearer Token 可被同网段主动攻击者截获，因此不要在酒店、访客 Wi-Fi 或公共网络直接使用。

离家使用建议：

1. 首选 `--access-mode tailscale`。它强制绑定 `127.0.0.1`，自动检测 MagicDNS，并使用 Tailscale Serve 提供 Tailnet 内 HTTPS。
2. 首次可以直接使用 Tailscale，无需先经 LAN 配对。Serve 尚未在 Tailnet 授权时，脚本只显示 Tailscale 提供的管理员链接；不会代替管理员确认，也不会为了继续安装而降低到明文公网访问。
3. 启动前检查现有 Serve 配置；端口或根路由冲突时 Agent 会拒绝覆盖。LAN 与 Tailscale 的受管切换只停止本项目的 LaunchAgent，不会结束未知占用进程；新模式验证失败时恢复原服务。
4. 自建方案应把 Agent 绑定到 loopback，再用 Caddy/Nginx 提供 HTTPS、证书和额外访问控制。
5. 不要使用 Tailscale Funnel，不要把 `0.0.0.0:17890` 端口映射到公网。
6. `--allow-public-networks` 只为高级反向代理兼容保留，不是远程模式的快捷开关。

完整步骤见 [REMOTE_ACCESS.md](REMOTE_ACCESS.md)。

## Threat Boundaries

- 拿到有效 Token 的客户端拥有供应商切换、Proxy 与 Failover 控制权限，应视作高敏感设备。
- iPhone 丢失时，从另一台已配对设备的授权管理中撤销该记录；也可以使用当前设备的“仅保留当前设备”原子清理其他授权。若没有任何仍可用的配对设备，在 Mac 删除 Agent 状态文件并重启会使所有 Token 失效。
- “已配对设备”表示未撤销的 Bearer Token 授权，不是实时在线数。Agent 根据请求 Token 返回唯一的 `isCurrent`，不会按可重复的设备名称猜测；批量清理始终保留当前请求者，持久化失败则完整回滚。
- Agent 复用当前 macOS 用户的 CC Switch 权限，因此不应以共享/高权限系统账户运行。
- Agent 可以复用已确认运行的桌面代理来配置 Takeover 和 Failover，但不会取得该进程的生命周期所有权。停止桌面代理会被拒绝；代理实时状态无法确认时，启停和自动补齐前置条件也会被拒绝，避免错误探测导致破坏性操作。
- 最近活动会持久化到 CC Switch 设置，内容包括远程供应商切换和 Auto Failover 启停。它不含 Provider secret，但设备管理员仍应按控制历史数据保护数据库和备份；该记录不构成桌面端完整审计日志。
- 错误响应不返回 Provider secret，但上游错误文本仍可能包含端点信息；不要公开 Debug 日志。

## Scope Limitations

本版本没有自行实现 TLS、远程推送、多因素远程审批或系统级 daemon sandbox。远程 TLS 由 Tailscale Serve 终止，入口仅对 Tailnet 身份开放；它仍不是匿名公网控制面。
