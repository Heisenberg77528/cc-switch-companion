# Architecture

```text
iPhone SwiftUI App
  URLSession + async/await
  Keychain / LocalAuthentication / AVFoundation
            |
            | HTTP(S), Bearer Token
            v
Mac Remote Agent (Axum)
  private-network guard / pairing / API models
            |
            v
CC Switch AppState and Service Layer
  ProviderService / ProxyService / usage services
  failover DAO / stream reachability / Database
            |
            v
Existing CC Switch configuration and client files
```

远程模式在 iPhone 与 Agent 之间增加 Tailscale 层：iPhone 访问 MagicDNS HTTPS，Tailscale Serve 在 Mac 上终止 TLS 并转发到 `127.0.0.1:17890`。Agent 不监听 LAN 或公网接口，且不使用 Tailscale Funnel。

iOS 首次启动不依赖 LAN 引导，可以直接选择 Tailscale 或自定义 HTTPS 并使用相应模式生成的二维码配对。Mac 端的 LAN 与 Tailscale 模式由同一个 `io.ccswitch.remote-agent` LaunchAgent 管理；切换会先验证端口和 Serve 归属，再替换服务，健康检查失败时恢复原 Agent，并只撤销本次新建的 Serve 入口。

## Ownership Boundaries

- iOS 只负责展示、用户确认、缓存和远程命令，不读取数据库或 Provider secret。
- Agent 负责认证、输入验证、模型归一化和调用上游 Service。
- Provider 切换、配置写入、Takeover、Proxy、Failover Queue 和健康检测仍由 CC Switch 业务层拥有。
- 未修改 CC Switch 数据库 Schema。

## Proxy Process Ownership

独立 Agent 的 `ProxyService` 与桌面 CC Switch 的 `ProxyService` 是两个进程内实例，但共享代理配置和 CC Switch 数据库。Agent 先检查自己拥有的运行实例，再对共享配置中的监听地址执行两次短间隔 `/status` 探测。结果归一化为 `running`、`stopped` 或 `unknown`；配置已启用但无法确认实时服务时使用 `unknown`，阻止启停和故障转移前置条件写入。

确认桌面代理正在运行后，Agent 可跳过重复启动，沿用标准备份、Live 配置和数据库流程来开启 Takeover，并据此启用 Auto Failover。进程所有权不会因此转移：Agent 只能停止自己启动的代理；停止桌面代理会返回 `proxy_managed_by_cc_switch_desktop`，由桌面 CC Switch 完成生命周期操作。

## Source Integration

Agent 通过本地 Rust path dependency 链接 `upstream/cc-switch/src-tauri`。新增的 `remote_bridge.rs` 只处理无法直接从 crate 外访问的上游编排入口，并公开：

- 原生/脚本 Usage 查询
- StreamCheck 健康检测及日志保存
- 上游规则一致的 Auto Failover 开关
- 验证并持久化 Failover Queue

Release 未设置 `--mock` 时只创建 `RealBackend`；MockBackend 仅用于开发和 API 测试。

## Remote Activity

Agent 将最近 100 条远程供应商切换及 Auto Failover 启停活动序列化到 CC Switch 的设置表，启动时恢复，因此不需要新增数据库 Schema 且可跨 Agent 重启保留。`/failover/events` 按应用过滤这组记录。该记录流只覆盖 Remote Agent 发起的动作，不会回放或抽取桌面 CC Switch 的完整 proxy log，所以不能视为桌面自动故障转移的完整审计历史。

## iOS State

`RemoteStore` 是主线程 Observation Store。它并发读取 status/apps 及 providers/failover/events，对每个写操作保留 pending 状态。最后一次成功快照缓存到 UserDefaults，并在离线时明确显示 Last Known Data；Bearer Token 仅进 Keychain。

## Compatibility

上游固定版本：CC Switch `3.19.2`，commit `967daa1a06e6177742a28e45731a19d4c476fa07`。升级上游时应先验证 bridge re-export、Database API、ProxyService 和 usage template 类型。
