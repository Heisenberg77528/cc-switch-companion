# Remote API

LAN 默认 Base URL：`http://<mac-lan-ip>:17890`。Tailscale 远程模式使用 Agent 自动检测的 `https://<mac-magicdns-name>`。除配对与探活外，所有请求都需要：

```http
Authorization: Bearer <pair-token>
Accept: application/json
```

错误统一为：

```json
{
  "error": {
    "code": "failover_prerequisites_missing",
    "message": "Local proxy is not running",
    "detail": null,
    "retryable": false
  }
}
```

## Public

| Method | Path | Description |
| --- | --- | --- |
| GET | `/healthz` | 进程探活，返回 `ok` |
| GET | `/api/v1/pairing/status` | 配对窗口状态和过期时间 |
| POST | `/api/v1/pair` | 使用 `{code, deviceName, attemptId}` 换取设备 Token；同一 `attemptId` 仅在同一 Agent 进程的恢复窗口内且原授权仍有效时可幂等重试 |

## Status and Devices

| Method | Path | Description |
| --- | --- | --- |
| GET | `/api/v1/status` | CC Switch/Agent 版本、主机、uptime、Proxy、Takeover、未撤销的配对授权数（兼容字段 `connectedDevices`，不表示在线数） |
| GET | `/api/v1/apps` | 动态应用列表与能力标记 |
| GET | `/api/v1/devices` | 已配对授权、lastSeen 与请求者专属的 `isCurrent` 标记 |
| DELETE | `/api/v1/devices/{id}` | 撤销指定的其他设备；禁止经此入口误删当前请求者 |
| DELETE | `/api/v1/devices/current` | 明确撤销当前请求者，成功返回 204，原 Token 随即失效 |
| DELETE | `/api/v1/devices/others` | 原子撤销其他全部授权并保留当前请求者，返回 `{revokedCount}` |
| POST | `/api/v1/pairing/rotate` | 轮换 10 分钟配对码 |

`lastSeen` 只表示该 Token 最近一次通过认证的请求时间，不是在线心跳。删除和批量清理会先持久化新状态再提交内存状态；写盘失败时不会产生部分撤销。

## Providers and Usage

| Method | Path | Description |
| --- | --- | --- |
| GET | `/api/v1/apps/{app}/providers` | 供应商、active、Usage、Health 和 `supportsHealthCheck` |
| GET | `/api/v1/apps/{app}/current-provider` | 当前供应商 ID |
| POST | `/api/v1/apps/{app}/providers/{providerId}/switch` | 通过上游 ProviderService 切换 |
| POST | `/api/v1/apps/{app}/providers/{providerId}/usage/refresh` | 刷新单个 Usage |
| POST | `/api/v1/providers/{providerId}/usage/refresh` | 兼容入口，body 必须含 `{app}` |
| POST | `/api/v1/providers/usage/refresh-all` | 刷新全部应用的全部供应商 |

`UsageSnapshot.state` 为 `never`、`available`、`unsupported` 或 `error`。不同供应商使用可扩展 `items[]` 返回 total/used/remaining/unit/planName/extra。

## Proxy

| Method | Path | Description |
| --- | --- | --- |
| GET | `/api/v1/proxy/status` | 运行状态、监听地址、连接/请求统计和失败次数 |
| POST | `/api/v1/proxy/start` | 无代理运行时启动 Agent 内的真实 ProxyService；已有匹配的桌面代理时幂等返回其状态 |
| POST | `/api/v1/proxy/stop` | 仅停止 Agent 自己拥有的代理并恢复 takeover；桌面进程拥有的代理返回 `proxy_managed_by_cc_switch_desktop` |

`ProxyStatus.runtimeState` 为 `running`、`stopped` 或 `unknown`。当共享配置显示 CC Switch 已启用代理，但 Agent 两次快速探测后仍无法取得与当前监听配置匹配的实时状态时，返回 `unknown`，不会把瞬时超时伪装成已停止。兼容字段 `running` 在此状态下为 `false`，客户端必须优先判断 `runtimeState`。状态未知时，启停代理及自动补齐 Failover 前置条件都会返回可重试的 `proxy_status_unknown`。

独立 Agent 可以读取桌面 CC Switch 代理的 `/status` 并复用它，但不能取得另一个进程中 `ProxyService` 的生命周期所有权。因此桌面代理可作为 Takeover/Failover 的运行前置条件，停止动作则必须回到 Mac 的 CC Switch 主应用完成。

## Failover

| Method | Path | Description |
| --- | --- | --- |
| GET | `/api/v1/apps/{app}/failover` | 状态、前置条件、队列、当前供应商、断路器 |
| POST | `/api/v1/apps/{app}/failover/enable` | body `{enableWithPrerequisites: true|false}` |
| POST | `/api/v1/apps/{app}/failover/disable` | 关闭故障转移 |
| GET | `/api/v1/apps/{app}/failover/queue` | 获取持久化队列 |
| PUT | `/api/v1/apps/{app}/failover/queue` | body `{providerIds: [...]}`，替换并持久化顺序 |
| GET | `/api/v1/apps/{app}/failover/events` | 按应用筛选的最近远程控制/切换活动 |

队列会验证未知/重复 Provider ID。启用 Failover 时若不自动补齐前置条件，缺少 Proxy、Takeover 或队列会返回结构化冲突错误。`enableWithPrerequisites: true` 会复用已确认运行的桌面代理，或在没有代理运行时启动 Agent 自己的代理，再按上游流程启用 Takeover；空队列可由上游规则使用当前供应商补齐。

事件存储为 CC Switch 设置中的全局最近 100 条 Remote Agent 活动，并在 Agent 正常重启后恢复；接口再按 `app` 过滤。当前只记录通过 Remote Agent 完成的供应商切换和 Auto Failover 启停，不会导入桌面 CC Switch 的全部 proxy log，也不保证包含桌面进程自动执行的每一次故障转移。

## Health

| Method | Path | Description |
| --- | --- | --- |
| GET | `/api/v1/providers/health` | 全部 Provider 当前 Health 快照 |
| POST | `/api/v1/providers/health/check` | 逐个触发全部健康检查 |
| POST | `/api/v1/apps/{app}/providers/{providerId}/health/check` | 精确触发单个检查 |
| POST | `/api/v1/providers/{providerId}/health/check` | 兼容入口，body 必须含 `{app}` |

Health 状态统一为 `healthy`、`slow`、`unavailable`、`unknown`，并可返回 latencyMs、httpStatus、error、lastCheck、retryCount、model 和 endpoint。

每个 Provider 同时返回 `supportsHealthCheck`。官方 OAuth Provider 的值为 `false`：它们没有可独立探测的稳定 endpoint，单个主动检查会返回 HTTP 400 / `health_check_unsupported`，批量检查会跳过它们，也不会用 `unknown` 覆盖来自真实代理请求的被动健康状态。客户端应隐藏这类 Provider 的主动检查按钮，并以实际请求状态为准。
