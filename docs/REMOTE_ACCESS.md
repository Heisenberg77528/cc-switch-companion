# 在外网安全使用

CC Switch Remote 的推荐远程方案是 **Tailscale + Tailscale Serve HTTPS**。它不需要路由器端口映射，也不会把 Agent 的明文 HTTP 端口暴露给互联网。

工作方式：

```text
iPhone App
  -> Tailscale 加密隧道
  -> https://这台Mac的MagicDNS名称
  -> Tailscale Serve（TLS 终止）
  -> http://127.0.0.1:17890
  -> CC Switch Remote Agent
```

Agent 在此模式下强制只监听 `127.0.0.1`。即使 Mac 接入公共 Wi-Fi，局域网内的其他设备也不能直接访问 `17890`。

## 1. 准备 Tailscale

1. 在 Mac 安装 [Tailscale for macOS](https://tailscale.com/download/mac)，登录自己的 Tailnet。
2. 在 iPhone 安装 Tailscale，登录**同一个** Tailnet，并允许其建立 VPN。
3. 在 Tailscale 管理页保持 MagicDNS 开启。Tailscale Serve 首次启用 HTTPS 时会给出一个管理页授权链接，需要由 Tailnet 管理员确认一次。

首次授权不会由脚本替你点击。若 Serve 尚未启用，启动命令会在 15 秒内停止等待、保留原 LAN 服务与 Serve 配置，并原样显示授权链接。打开链接确认后，重新执行同一条 `start_remote_agent.sh tailscale` 命令即可继续。

当前电脑尚未检测到 Tailscale 时，Agent 会直接给出安装提示，不会退回到不安全的公网 HTTP。

## 2. 只读预检

```bash
cd /path/to/cc-switch-companion
./scripts/start_remote_agent.sh check
```

预检不会启动 Agent，也不会修改 Tailscale Serve。成功时会显示：

- Tailscale 连接状态
- Mac 的 MagicDNS 名称
- iPhone 应填写的 `https://...` 地址
- HTTPS 端口是否已经被其他 Serve 服务占用

`HTTPS 443: 尚未配置，将在启动 Agent 时创建` 是正常的预检结果，不代表 Tailscale 连接失败。`check` 只读取状态，不会创建 Serve，也不会触发管理员授权；继续运行 `./scripts/start_remote_agent.sh tailscale` 后，若 Tailnet 尚未允许 Serve，命令才会打印 `https://login.tailscale.com/f/serve?...` 管理员授权链接。由 Tailnet 管理员打开并确认后，再原样重跑该启动命令。

若 `443` 已被占用，可以检查其他端口：

```bash
./scripts/start_remote_agent.sh check --tailscale-https-port 8443
```

## 3. 启动或切换到远程模式

第一次使用时可以直接选择 Tailscale，不需要先完成一次局域网配对。运行：

```bash
cd /path/to/cc-switch-companion
./scripts/start_remote_agent.sh tailscale
```

该命令管理唯一的 `io.ccswitch.remote-agent` 登录自启服务。若之前安装的是 LAN 模式，它会以受管事务完成平滑切换，不需要手动停止旧 Agent，也不会再启动第二个实例。这里的“平滑切换”指 Mac 端服务会保留旧配置以便失败回滚；由于服务器地址从 LAN HTTP 变为 MagicDNS HTTPS，iPhone 仍需扫描本次输出的新二维码或重新填写地址。

脚本会完成以下动作：

1. 自动寻找 PATH、Tailscale macOS App、Homebrew 目录中的 CLI。
2. 确认 Tailscale 已登录且本机在线。
3. 检查现有 Serve 配置，发现冲突时停止并说明原因，绝不覆盖其他服务。
4. 确认 `17890` 只由本项目受管 Agent 占用，再配置 Tailnet 内可见的 HTTPS 入口；不会把不明进程接入 Tailnet。
5. 只停止本项目已注册的旧 LaunchAgent，等待端口真正释放，再以 `127.0.0.1:17890` 启动远程模式。
6. 验证本机与 Tailnet HTTPS 健康检查，打印新的 Server URL、配对码和二维码；新模式启动失败时恢复切换前的 Agent，并仅在本次新建 Serve 时撤销该入口。

若使用非默认端口，启动命令也要带相同参数：

```bash
./scripts/start_remote_agent.sh tailscale --tailscale-https-port 8443
```

不要使用 `tailscale funnel`。Funnel 会把服务公开到整个互联网，本项目没有使用它。

若脚本报告 `17890` 仍由其他进程占用，说明它不是当前受管的 LaunchAgent。脚本会保持原配置并显示占用进程，不会擅自结束它。请先确认该进程确实是你手动启动的旧 Agent，再在对应终端按 `Control-C` 后重试。

## 4. iPhone 配对和外网验证

1. iPhone 连接 Tailscale。
2. 在 App 中选择重新配对，扫描脚本本次输出的二维码；手动填写时必须使用输出中的 `https://...` URL。
3. 先在 iPhone Safari 打开 `https://.../healthz`，应显示 `ok`。
4. 关闭 iPhone Wi-Fi、改用蜂窝网络后再次刷新 App。只要 iPhone 的 Tailscale 仍处于已连接状态，就应能访问家中 Mac。

远程可用还要求 Mac 开机、未休眠、已联网，并且 Agent 与 Tailscale 都在运行。若 Mac 完全休眠，手机无法主动唤醒普通家用网络后的 Mac。

## 5. 登录自启与管理

`start_remote_agent.sh tailscale` 已经安装或更新当前用户的 LaunchAgent，无需保持终端窗口打开。也可以直接运行等价的底层安装命令：

```bash
cd /path/to/cc-switch-companion
./scripts/install_remote_agent_launchd.sh tailscale
```

脚本会先构建 Agent、执行只读 Tailscale 预检，再把发布二进制安装到 `~/Library/Application Support/CCSwitchRemote/bin` 并注册 `io.ccswitch.remote-agent`。自启服务不会直接从受 macOS 隐私保护的工程目录运行，因此锁屏或重新登录后也能可靠启动。

若远程模式使用 `8443`，自启安装也必须指定同一端口：

```bash
./scripts/install_remote_agent_launchd.sh tailscale 8443
```

日志路径：

```text
~/Library/Logs/CCSwitchRemote/agent.log
~/Library/Logs/CCSwitchRemote/agent-error.log
```

检查状态：

```bash
launchctl print "gui/$UID/io.ccswitch.remote-agent"
tail -f "$HOME/Library/Logs/CCSwitchRemote/agent.log"
```

停用登录自启：

```bash
launchctl bootout "gui/$UID/io.ccswitch.remote-agent"
```

移除 Tailnet HTTPS 入口（把 `443` 换成实际使用的端口）：

```bash
tailscale serve --https=443 off
```

若 CLI 来自 Mac App，可使用：

```bash
/Applications/Tailscale.app/Contents/MacOS/Tailscale serve --https=443 off
```

## 6. 故障排查

```bash
tailscale status
tailscale serve status
curl https://你的Mac名称.你的Tailnet.ts.net/healthz
lsof -nP -iTCP:17890 -sTCP:LISTEN
```

- `未找到 Tailscale`：先安装 Mac 客户端；也可用 `--tailscale-cli /绝对路径/tailscale` 指定 CLI。
- `当前状态不是 Running`：打开 Tailscale 并登录。
- `Serve is not enabled on your tailnet`：打开错误信息中的 `login.tailscale.com/f/serve?...` 链接，由 Tailnet 管理员启用 Serve，然后重新运行原命令。脚本不会无限等待，也不会在未授权时停掉可用的 LAN Agent。
- `HTTPS 端口已被占用`：改用 `--tailscale-https-port 8443`，预检和启动必须保持一致。
- `127.0.0.1:17890 已有服务响应`：旧版脚本曾尝试启动第二个 Agent；新版普通启动命令会自动切换受管服务。若仍出现占用提示，运行 `lsof -nP -iTCP:17890 -sTCP:LISTEN`，确认并手动停止不属于 `io.ccswitch.remote-agent` 的前台实例。
- Safari 能访问、App 不能访问：重新配对，确保 App 保存的是 `https://...`，不是旧的 `192.168.x.x` 地址。
- 离家后失联：确认 iPhone Tailscale 已连接、Mac 未休眠、LaunchAgent 正常运行。
- 同时使用其他 VPN：iOS 通常只能让一个 VPN 隧道接管流量，请确认 Tailscale 路由仍然生效。

<a id="iphone-single-vpn"></a>

## iPhone 只能同时使用一个 VPN

iOS 和 Android 都只允许一个 Packet Tunnel VPN 同时处于活动状态，因此 iPhone 上不能同时打开 Tailscale 与圈叉。这不是本 App 或分流规则配置错误；Tailscale 的官方兼容性说明也明确记录了这一平台限制。

按安全性排序有两条可行路线：

1. **推荐：iPhone 只连接 Tailscale，并使用 Exit Node。** Exit Node 同时承载 Tailnet 与公网流量，因此 CC Switch Remote 继续保留在私有 Tailnet 内，Google 等公网请求也可以从 Exit Node 所在地区出口。可选择 Tailscale 的 Mullvad Exit Node 付费附加项，或在合适地区部署自己的 Tailscale Exit Node。不要默认把这台同时运行圈叉的 Mac 当 Exit Node；双 VPN 出口链路更复杂，应单独做断网回滚测试后再决定。
2. **保留圈叉作为 iPhone 唯一 VPN，Remote 改走普通公网 HTTPS。** App 已支持“自定义 HTTPS”，但入口必须放在有严格身份验证、限速与审计的反向代理或中继之后。不要直接映射 `17890`，也不要直接把当前 Agent 切到 Tailscale Funnel：Funnel 会让任何拿到 URL 的公网设备都能访问服务，而且不应用 Tailnet ACL。启用这条路线前，应先实现专门的公网暴露模式，例如完成配对后关闭公网配对接口、增加第二层访问控制和撤销机制。

如果希望保留类似圈叉的“只代理指定网站”，可在 Linux VPS 上配置 [Tailscale App Connector](https://tailscale.com/docs/features/app-connectors)，只把指定域名经 VPS 转发，同时让 CC Switch Remote 继续走同一个 Tailscale 隧道。这比 Exit Node 更接近规则分流，但 Google/YouTube 涉及的域名和共享 IP 较多，配置、验证和维护成本明显更高，适合作为进阶方案而不是第一步。

Tailscale 的 VPN On Demand 可以按 Wi-Fi、蜂窝网络或 `*.ts.net` 域名自动启停，减少手动切换，但它仍不能突破 iOS 的“同一时间一个 VPN”限制。

官方参考：

- [Tailscale：与其他 VPN 共存](https://tailscale.com/docs/reference/faq/other-vpns)
- [Tailscale Exit Nodes](https://tailscale.com/docs/features/exit-nodes)
- [Tailscale Mullvad Exit Nodes](https://tailscale.com/docs/features/exit-nodes/mullvad-exit-nodes)
- [Tailscale Funnel 与设备共享的区别](https://tailscale.com/docs/reference/funnel-vs-sharing)

## 7. 保留局域网模式

原有 LAN 模式仍可使用，并由同一个 LaunchAgent 管理：

```bash
./scripts/start_remote_agent.sh lan
```

该命令会平滑切换到 LAN 监听。LAN HTTP 只适合可信家庭网络。不要在路由器上转发 `17890`，也不要为了外网使用添加 `--allow-public-networks`。此前建立的 Tailscale Serve 入口需要按第 5 节的 `tailscale serve --https=... off` 命令单独移除。

开发时若确实需要前台运行，可先停用登录自启服务，再使用显式调试命令：

```bash
launchctl bootout "gui/$UID/io.ccswitch.remote-agent"
./scripts/start_remote_agent.sh foreground tailscale
```

脚本会拒绝在登录自启服务仍运行时创建前台第二实例。
