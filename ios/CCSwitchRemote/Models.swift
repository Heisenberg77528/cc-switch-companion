import Foundation

struct SystemStatus: Codable {
    let ccSwitchVersion: String
    let agentVersion: String
    let hostName: String
    let uptimeSeconds: UInt64
    let proxy: ProxyStatus
    let takeoverActive: Bool
    let connectedDevices: Int
    let connectedApps: [ConnectedApp]
}

extension SystemStatus {
    func replacingConnectedDevices(with connectedDevices: Int) -> SystemStatus {
        SystemStatus(
            ccSwitchVersion: ccSwitchVersion,
            agentVersion: agentVersion,
            hostName: hostName,
            uptimeSeconds: uptimeSeconds,
            proxy: proxy,
            takeoverActive: takeoverActive,
            connectedDevices: connectedDevices,
            connectedApps: connectedApps
        )
    }

    func replacingProxy(with proxy: ProxyStatus) -> SystemStatus {
        SystemStatus(
            ccSwitchVersion: ccSwitchVersion,
            agentVersion: agentVersion,
            hostName: hostName,
            uptimeSeconds: uptimeSeconds,
            proxy: proxy,
            takeoverActive: takeoverActive,
            connectedDevices: connectedDevices,
            connectedApps: connectedApps
        )
    }

    func replacingTakeoverActive(with takeoverActive: Bool) -> SystemStatus {
        SystemStatus(
            ccSwitchVersion: ccSwitchVersion,
            agentVersion: agentVersion,
            hostName: hostName,
            uptimeSeconds: uptimeSeconds,
            proxy: proxy,
            takeoverActive: takeoverActive,
            connectedDevices: connectedDevices,
            connectedApps: connectedApps
        )
    }

    func replacingCurrentProvider(for appID: String, with providerID: String) -> SystemStatus {
        SystemStatus(
            ccSwitchVersion: ccSwitchVersion,
            agentVersion: agentVersion,
            hostName: hostName,
            uptimeSeconds: uptimeSeconds,
            proxy: proxy,
            takeoverActive: takeoverActive,
            connectedDevices: connectedDevices,
            connectedApps: connectedApps.map { app in
                guard app.id == appID else { return app }
                return ConnectedApp(id: app.id, name: app.name, currentProviderId: providerID)
            }
        )
    }
}

struct ConnectedApp: Codable, Identifiable {
    let id: String
    let name: String
    let currentProviderId: String?
}

struct PairedDevice: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let pairedAt: String
    let lastSeen: String?
    let isCurrent: Bool

    init(
        id: String,
        name: String,
        pairedAt: String,
        lastSeen: String?,
        isCurrent: Bool = false
    ) {
        self.id = id
        self.name = name
        self.pairedAt = pairedAt
        self.lastSeen = lastSeen
        self.isCurrent = isCurrent
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, pairedAt, lastSeen, isCurrent
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        pairedAt = try container.decode(String.self, forKey: .pairedAt)
        lastSeen = try container.decodeIfPresent(String.self, forKey: .lastSeen)
        isCurrent = try container.decodeIfPresent(Bool.self, forKey: .isCurrent) ?? false
    }
}

struct RemoteApp: Codable, Identifiable {
    let id: String
    let name: String
    let supportsSwitching: Bool
    let supportsProxy: Bool
    let supportsFailover: Bool
}

struct ProxyStatus: Codable {
    let running: Bool
    let runtimeState: String?
    let address: String
    let port: UInt16
    let activeConnections: Int
    let totalRequests: UInt64
    let successRequests: UInt64
    let failedRequests: UInt64
    let uptimeSeconds: UInt64
    let currentProvider: String?
    let lastError: String?
    let failoverCount: UInt64
}

extension ProxyStatus {
    var runtimeStateIsKnown: Bool {
        runtimeState?.lowercased() != "unknown"
    }
}

struct Provider: Codable, Identifiable {
    let id: String
    let name: String
    let providerType: String
    let enabled: Bool
    let active: Bool
    let notes: String?
    let usage: UsageSnapshot
    let health: HealthSnapshot
    let supportsHealthCheck: Bool

    init(
        id: String,
        name: String,
        providerType: String,
        enabled: Bool,
        active: Bool,
        notes: String?,
        usage: UsageSnapshot,
        health: HealthSnapshot,
        supportsHealthCheck: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.providerType = providerType
        self.enabled = enabled
        self.active = active
        self.notes = notes
        self.usage = usage
        self.health = health
        self.supportsHealthCheck = supportsHealthCheck
            ?? Self.legacySupportsHealthCheck(providerType: providerType)
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case providerType
        case enabled
        case active
        case notes
        case usage
        case health
        case supportsHealthCheck
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let providerType = try container.decode(String.self, forKey: .providerType)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            name: try container.decode(String.self, forKey: .name),
            providerType: providerType,
            enabled: try container.decode(Bool.self, forKey: .enabled),
            active: try container.decode(Bool.self, forKey: .active),
            notes: try container.decodeIfPresent(String.self, forKey: .notes),
            usage: try container.decode(UsageSnapshot.self, forKey: .usage),
            health: try container.decode(HealthSnapshot.self, forKey: .health),
            supportsHealthCheck: try container.decodeIfPresent(Bool.self, forKey: .supportsHealthCheck)
        )
    }

    private static func legacySupportsHealthCheck(providerType: String) -> Bool {
        providerType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "official"
    }
}

extension Provider {
    var healthCheckUnavailableMessage: String {
        if providerType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "official" {
            return "官方 OAuth 无法单独探测。以下来自 CC Switch 的实际转发记录，并非实时检测。"
        }
        return "此供应商无法单独探测。以下来自 CC Switch 的实际转发记录，并非实时检测。"
    }

    func replacing(active: Bool? = nil, usage: UsageSnapshot? = nil, health: HealthSnapshot? = nil) -> Provider {
        Provider(
            id: id,
            name: name,
            providerType: providerType,
            enabled: enabled,
            active: active ?? self.active,
            notes: notes,
            usage: usage ?? self.usage,
            health: health ?? self.health,
            supportsHealthCheck: supportsHealthCheck
        )
    }
}

struct UsageSnapshot: Codable {
    let state: String
    let items: [UsageItem]
    let lastRefresh: String?
    let error: String?
}

struct UsageItem: Codable, Identifiable {
    var id: String {
        [
            planName ?? "usage",
            total.map { String($0) } ?? "",
            used.map { String($0) } ?? "",
            remaining.map { String($0) } ?? "",
            unit ?? "",
            extra ?? ""
        ].joined(separator: "|")
    }
    let planName: String?
    let total: Double?
    let used: Double?
    let remaining: Double?
    let unit: String?
    let extra: String?
}

struct HealthSnapshot: Codable {
    let status: String
    let latencyMs: UInt64?
    let httpStatus: UInt16?
    let error: String?
    let lastCheck: String?
    let retryCount: UInt32?
    let model: String?
    let endpoint: String?
}

struct FailoverStatus: Codable {
    let enabled: Bool
    let proxyEnabled: Bool
    let takeoverEnabled: Bool
    let queue: [FailoverQueueItem]
    let currentProvider: String?
    let activeFailoverState: String
    let prerequisiteStatus: Prerequisites
    let circuitBreaker: CircuitBreakerInfo
}

extension FailoverStatus {
    func replacing(
        enabled: Bool? = nil,
        queue: [FailoverQueueItem]? = nil,
        currentProvider: String? = nil
    ) -> FailoverStatus {
        let nextQueue = (queue ?? self.queue).enumerated().map { index, item in
            item.replacingPriority(index + 1)
        }
        let queueConfigured = !nextQueue.isEmpty
        let reasons = prerequisiteStatus.reasons.filter { reason in
            !reason.localizedCaseInsensitiveContains("queue") && !reason.contains("队列")
        }
        let nextReasons = queueConfigured ? reasons : reasons + ["故障转移队列为空"]
        let prerequisites = Prerequisites(
            proxyRunning: prerequisiteStatus.proxyRunning,
            takeoverEnabled: prerequisiteStatus.takeoverEnabled,
            queueConfigured: queueConfigured,
            ready: prerequisiteStatus.proxyRunning && prerequisiteStatus.takeoverEnabled && queueConfigured,
            reasons: nextReasons
        )
        return FailoverStatus(
            enabled: enabled ?? self.enabled,
            proxyEnabled: proxyEnabled,
            takeoverEnabled: takeoverEnabled,
            queue: nextQueue,
            currentProvider: currentProvider ?? self.currentProvider,
            activeFailoverState: (enabled ?? self.enabled) ? "armed" : "disabled",
            prerequisiteStatus: prerequisites,
            circuitBreaker: circuitBreaker
        )
    }
}

struct Prerequisites: Codable {
    let proxyRunning: Bool
    let takeoverEnabled: Bool
    let queueConfigured: Bool
    let ready: Bool
    let reasons: [String]
}

struct CircuitBreakerInfo: Codable {
    let failureThreshold: UInt32
    let successThreshold: UInt32
    let timeoutSeconds: UInt32
    let errorRateThreshold: Double
    let minimumRequests: UInt32
}

struct FailoverQueueItem: Codable, Identifiable {
    var id: String { providerId }
    let providerId: String
    let providerName: String
    let priority: Int
    let health: HealthSnapshot
}

extension FailoverQueueItem {
    func replacingPriority(_ priority: Int) -> FailoverQueueItem {
        FailoverQueueItem(
            providerId: providerId,
            providerName: providerName,
            priority: priority,
            health: health
        )
    }

    func replacingHealth(_ health: HealthSnapshot) -> FailoverQueueItem {
        FailoverQueueItem(
            providerId: providerId,
            providerName: providerName,
            priority: priority,
            health: health
        )
    }
}

struct FailoverEvent: Codable, Identifiable {
    let id: String
    let timestamp: String
    let app: String
    let fromProvider: String?
    let toProvider: String?
    let reason: String
    let retries: UInt32
    let result: String
}

struct SwitchResponse: Codable {
    let success: Bool
    let previousProvider: String?
    let currentProvider: String
    let timestamp: String
}

struct RefreshAllResponse: Codable {
    let results: [ProviderRefreshResult]
}

struct ProviderRefreshResult: Codable {
    let app: String
    let providerId: String
    let usage: UsageSnapshot
}

struct PairResponse: Codable {
    let deviceId: String
    let token: String
    let hostName: String
    let baseURL: String
    let pairedAt: String

    private enum CodingKeys: String, CodingKey {
        case deviceId, token, hostName, baseURL, baseUrl, pairedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try container.decode(String.self, forKey: .deviceId)
        token = try container.decode(String.self, forKey: .token)
        hostName = try container.decode(String.self, forKey: .hostName)
        baseURL = try container.decodeIfPresent(String.self, forKey: .baseURL)
            ?? container.decode(String.self, forKey: .baseUrl)
        pairedAt = try container.decode(String.self, forKey: .pairedAt)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(deviceId, forKey: .deviceId)
        try container.encode(token, forKey: .token)
        try container.encode(hostName, forKey: .hostName)
        try container.encode(baseURL, forKey: .baseURL)
        try container.encode(pairedAt, forKey: .pairedAt)
    }
}

struct RevokeOtherDevicesResponse: Codable, Equatable {
    let revokedCount: Int
}

struct APIError: Codable { let error: ErrorBody }

struct ErrorBody: Codable {
    let code: String
    let message: String
    let detail: String?
    let retryable: Bool

    private enum CodingKeys: String, CodingKey {
        case code, message, detail, retryable
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decode(String.self, forKey: .code)
        message = try container.decode(String.self, forKey: .message)
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
        retryable = try container.decodeIfPresent(Bool.self, forKey: .retryable) ?? false
    }

    init(code: String, message: String, detail: String? = nil, retryable: Bool = false) {
        self.code = code
        self.message = message
        self.detail = detail
        self.retryable = retryable
    }
}
