# CC Switch Companion for iPhone

CC Switch Companion 是一个非官方 SwiftUI iPhone App，通过 Mac 上的 Remote Agent 调用 CC Switch 原有 Rust Service Layer。iPhone 不读取 SQLite、不持有供应商 API Key，也不自行实现供应商切换或故障转移算法。

当前版本：`0.3.2 (9)`

## 交付内容

- `ios/`：iOS 17+ SwiftUI 工程、真实 URLSession 客户端、Keychain、Face ID、二维码扫描和单元测试。
- `mac-agent/`：Rust/Axum Remote Agent，Release 默认连接真实 CC Switch 数据和 Service Layer。
- `patches/`：针对 CC Switch `3.19.2` 的 Remote Bridge 补丁；上游源码由初始化脚本按固定 commit 拉取。
- `docs/`：配对、远程访问、安全边界、API 与重新签名说明。

> 本仓库不包含真实供应商资料、API Key、Tailnet 地址、签名证书或本机构建产物。

## 启动 Mac Agent

在与 CC Switch 相同的 macOS 用户账户下运行。可信家庭局域网使用：

```bash
git clone https://github.com/Heisenberg77528/cc-switch-companion.git
cd cc-switch-companion
./scripts/bootstrap_upstream.sh
./scripts/start_remote_agent.sh lan
```

该命令安装或更新唯一的登录自启 Agent。LAN 模式监听 `0.0.0.0:17890`，自动选择局域网地址，读取 CC Switch 的现有数据库和配置，并打印 10 分钟有效的配对码、配对 URI 和二维码。

前台运行仅用于开发调试，脚本会拒绝在登录自启 Agent 旁再创建第二实例。常用调试参数：

```bash
launchctl bootout "gui/$UID/io.ccswitch.remote-agent"
./scripts/start_remote_agent.sh foreground lan \
  --bind 0.0.0.0:17890 \
  --public-base-url http://192.168.1.20:17890
```

- `--allow-public-networks`：解除默认私网来源限制。只有在前方有 TLS、VPN 和访问控制时才应使用。
- `--state-path /path/to/agent.json`：更改已配对设备状态文件。
- `--mock`：开发模拟模式；Release 默认不启用。

## 在外面连接家里的 Mac

推荐使用 Tailscale，不需要路由器端口映射：

```bash
cd /path/to/cc-switch-companion
./scripts/start_remote_agent.sh check
./scripts/start_remote_agent.sh tailscale
```

可以首次直接使用 Tailscale，不需要先在局域网配对。普通启动命令会安装或更新唯一的 `io.ccswitch.remote-agent` 登录自启服务；若现有服务是 LAN 模式，会自动停止它、等待端口释放并切换，不会再创建争抢 `17890` 的第二个 Agent。远程模式强制只监听 `127.0.0.1`，再由 Tailscale Serve 提供仅 Tailnet 内可访问的 HTTPS 地址。首次启用 Serve 时，脚本会显示 Tailscale 管理页授权链接并在 15 秒内安全退出；确认授权后重新运行同一命令即可。Mac 与 iPhone 需要登录同一个 Tailnet；iPhone 在蜂窝网络下也可连接。完整流程见 [docs/REMOTE_ACCESS.md](docs/REMOTE_ACCESS.md)。

## iPhone 配对

1. LAN 模式下保证 iPhone 与 Mac 在同一可信局域网；离家访问则按 [远程访问指南](docs/REMOTE_ACCESS.md) 配置 Tailscale。
2. 启动 Agent，保留终端中的二维码和 8 位短期配对码。
3. 打开 App，选择与 Agent 一致的“局域网连接”“直接使用 Tailscale”或“自定义 HTTPS”，然后扫描二维码；也可手动填写服务器地址和配对码。
4. 登录自启模式下如需新码，运行 `./scripts/refresh_pairing_code.sh`，只扫描该命令本次输出的二维码。
5. 成功后，长期随机 Token 只保存在 iPhone Keychain；Mac 只保存其 SHA-256 哈希。

Tailscale 模式会自动检测 MagicDNS HTTPS URL，不需要手填 `--public-base-url`。自建反向代理时仍可用 `--public-base-url https://mac.example.com`。“设置”中的“配对新的 Mac”可重新配对。

## 使用

- “总览”：查看连接、代理、当前应用/供应商、余额摘要和故障转移状态；支持下拉刷新和代理启停。
- “供应商”：切换应用、刷新单个或全部用量、对支持的供应商手动健康检查、切换当前供应商。官方 OAuth 供应商以实际请求状态为准，不显示无效的独立健康检查按钮。
- “故障转移”：启停故障转移，查看前置条件、断路器和最近事件，添加、删除和拖动排序队列。
- “设置”：配置局域网或远程服务器、测试连接、重新配对、启用 Face ID，并管理 Mac Agent 中仍有效的设备授权。首页的“已配对设备”是未撤销授权数，不是实时在线数；设备管理可精确标记当前 iPhone、逐条撤销旧授权，或一次性仅保留当前设备。

启用 Failover 时，App 会明确请求 `enableWithPrerequisites`。Mac Agent 会先确认当前代理的实时状态：若代理由桌面 CC Switch 运行，则复用该代理来补齐对应 App Takeover；若没有代理运行，才通过 CC Switch Service Layer 启动 Agent 自己管理的 Proxy。随后由上游业务层验证或补齐队列并开启 Auto Failover。若代理配置显示已启用、但快速重试后仍无法确认实时状态，App 会显示“状态未知”并隐藏不可靠的代理动作，Agent 也会拒绝依赖该状态的写操作，不会误报为“已停止”。余额刷新不受支持时返回 `unsupported`，不会伪造数据。

## 构建 iOS 与 IPA

需要 Xcode、Xcode Command Line Tools 和 XcodeGen：

```bash
cd /path/to/cc-switch-companion
./scripts/build_ipa.sh
```

脚本执行真实 iPhoneOS Release 编译，但关闭代码签名，然后生成 `.app`、`.ipa` 和包含 dSYM 的可重新签名 `.xcarchive` 结构。脚本会核对 iOS 与 Mac Agent 版本、Bundle ID、arm64 设备架构、App 图标、未签名状态和 IPA 目录结构；IPA 内部固定为 `Payload/CCSwitchRemote.app`，校验值写入 `dist/SHA256SUMS.txt`。只有全部校验通过后才会替换上一版 `dist` 产物。

重新签名与安装见 [docs/RESIGN_IPA.md](docs/RESIGN_IPA.md)。完整接口见 [docs/API.md](docs/API.md)。

安装时需要先用企业、Ad Hoc 或 Development 证书重新签名。完成签名后，可通过企业 MDM、Apple Configurator 或 Xcode 的 Devices and Simulators 安装；unsigned IPA 不能直接安装到 iPhone。

Simulator 验收必须使用带完整本地签名的构建，才能真实读写 Keychain：

```bash
./scripts/build_simulator.sh install
```

不要给 Simulator 构建传入 `CODE_SIGNING_ALLOWED=NO`；这种包虽然可能启动，但配对成功后会因缺少 `application-identifier` 而无法保存令牌。

## 验证

```bash
cd mac-agent
cargo fmt --check
cargo check
cargo test
cargo build --release

cd ..
./scripts/build_ipa.sh
./scripts/build_simulator.sh build
(cd dist && shasum -a 256 -c SHA256SUMS.txt)
```

## 已知限制

- Agent 内部的 `ProxyService` 可以完整控制由本 Agent 启动的真实代理。它可以探测并复用另一个 CC Switch 桌面进程拥有的代理来开启接管和故障转移，但不能停止该桌面进程内的代理；关闭时会返回明确冲突，需在 Mac 的 CC Switch 中操作。
- GitHub Copilot、xAI 等依赖 Tauri-owned OAuth Manager 的 Usage 查询在独立 Agent 中返回 `unsupported`；原生余额、Token Plan、官方订阅和脚本路径复用上游服务。
- Recent Failover Events 最多持久化 100 条由 Remote Agent 记录的远程供应商切换和 Auto Failover 启停活动，正常重启后仍会保留。它不是对全部 CC Switch proxy log 的抽取，因此不包含桌面 CC Switch 进程产生的完整自动故障转移历史。
- 默认 LAN HTTP 只适合可信家庭网络。离家访问已提供 Tailscale Serve HTTPS 模式；不要把 `17890` 直接映射到公网。
- iOS 只能同时运行一个 Packet Tunnel VPN，因此不能在手机上同时启用 Tailscale 与圈叉。需要同时访问 Tailnet 和普通互联网时，推荐让 iPhone 只连接 Tailscale，并选择一个可访问目标网站的 Exit Node；另一条路线是保留圈叉、改用经过额外加固的公网 HTTPS 入口，不能直接公开 Agent。方案比较见 [docs/REMOTE_ACCESS.md](docs/REMOTE_ACCESS.md#iphone-single-vpn)。

## 上游与许可

本项目不是 CC Switch 官方产品。运行 `./scripts/bootstrap_upstream.sh` 会拉取 [farion1231/cc-switch](https://github.com/farion1231/cc-switch) `3.19.2`（commit `967daa1a06e6177742a28e45731a19d4c476fa07`）并应用 Remote Agent 所需的少量桥接改动；上游源码继续适用其 MIT License。其余原创代码目前未授予额外的开源许可。
