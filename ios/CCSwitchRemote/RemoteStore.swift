import Foundation
import LocalAuthentication
import Observation

private enum FetchResult<Value> {
    case success(Value)
    case failure(Error)
}

private func captureResult<Value>(
    _ operation: @escaping () async throws -> Value
) async throws -> FetchResult<Value> {
    do {
        return .success(try await operation())
    } catch is CancellationError {
        throw CancellationError()
    } catch let error as URLError where error.code == .cancelled {
        throw CancellationError()
    } catch {
        return .failure(error)
    }
}

private struct AppRefreshContext: Equatable {
    let id: UUID
    let appID: String
    let connectionGeneration: UInt64
}

private struct PairedDeviceRefreshContext: Equatable {
    let id: UUID
    let connectionGeneration: UInt64
    let deviceMutationRevision: UInt64
}

@MainActor
@Observable
final class RemoteStore {
    var baseURL = UserDefaults.standard.string(forKey: "remote.baseURL") ?? ""
    var hostName = UserDefaults.standard.string(forKey: "remote.hostName") ?? "Mac"
    var status: SystemStatus?
    var statusIsFresh = false
    var apps: [RemoteApp] = []
    var providers: [Provider] = []
    var failover: FailoverStatus?
    var events: [FailoverEvent] = []
    var pairedDevices: [PairedDevice] = []
    var pairedDevicesAreFresh = false
    var providerSnapshotsByApp: [String: [Provider]] = [:]
    var failoverSnapshotsByApp: [String: FailoverStatus] = [:]
    var eventsByApp: [String: [FailoverEvent]] = [:]
    var providerSnapshotsAreFresh: [String: Bool] = [:]
    var failoverSnapshotsAreFresh: [String: Bool] = [:]
    var eventSnapshotsAreFresh: [String: Bool] = [:]
    var providerSnapshotUpdatedAt: [String: Date] = [:]
    var failoverSnapshotUpdatedAt: [String: Date] = [:]
    var eventSnapshotUpdatedAt: [String: Date] = [:]
    var selectedApp = UserDefaults.standard.string(forKey: "remote.selectedApp") ?? "codex" {
        didSet {
            guard selectedApp != oldValue else { return }
            UserDefaults.standard.set(selectedApp, forKey: "remote.selectedApp")
        }
    }
    var isLoading = false
    var pendingOperations: Set<String> = []
    var errorMessage: String?
    var confirmationMessage: String?
    var isConnected = false
    var lastUpdatedAt = UserDefaults.standard.object(forKey: "remote.lastUpdatedAt") as? Date
    var requireBiometrics = UserDefaults.standard.bool(forKey: "remote.requireBiometrics")
    var isUnlocked = !UserDefaults.standard.bool(forKey: "remote.requireBiometrics")
    private(set) var currentDeviceID = UserDefaults.standard.string(forKey: "remote.deviceId")

    private let clientOverride: APIClient?
    private let pairingClientOverride: APIClient?
    private var loadingOperations: Set<String> = []
    private var loadedAppID = ""
    @ObservationIgnored private var refreshTask: Task<Bool, Never>?
    @ObservationIgnored private var refreshTaskID: UUID?
    @ObservationIgnored private var appRefreshTask: Task<Bool, Never>?
    @ObservationIgnored private var appRefreshContext: AppRefreshContext?
    @ObservationIgnored private var pairedDeviceRefreshTask: Task<Bool, Never>?
    @ObservationIgnored private var pairedDeviceRefreshContext: PairedDeviceRefreshContext?
    @ObservationIgnored private var connectionGeneration: UInt64 = 0
    @ObservationIgnored private var pairedDeviceMutationRevision: UInt64 = 0
    @ObservationIgnored private var knownPairedDeviceCount: Int?

    private var token: String? { Keychain.load("ccswitch.remote.token") }
    private static let deviceManagementUpdateMessage =
        "Mac Agent 版本较旧，尚不支持这项设备授权操作。请先更新 Mac Agent。"

    init(
        client: APIClient? = nil,
        pairingClient: APIClient? = nil,
        loadPersistedState: Bool = true
    ) {
        clientOverride = client
        pairingClientOverride = pairingClient
        if loadPersistedState {
            loadCache()
        } else {
            baseURL = client?.baseURL.absoluteString ?? ""
            hostName = "Mac"
            status = nil
            statusIsFresh = false
            apps = []
            providers = []
            failover = nil
            events = []
            pairedDevices = []
            pairedDevicesAreFresh = false
            providerSnapshotsByApp = [:]
            failoverSnapshotsByApp = [:]
            eventsByApp = [:]
            providerSnapshotsAreFresh = [:]
            failoverSnapshotsAreFresh = [:]
            eventSnapshotsAreFresh = [:]
            providerSnapshotUpdatedAt = [:]
            failoverSnapshotUpdatedAt = [:]
            eventSnapshotUpdatedAt = [:]
            selectedApp = "codex"
            lastUpdatedAt = nil
            requireBiometrics = false
            isUnlocked = true
            currentDeviceID = nil
        }
        loadedAppID = selectedApp
    }

    func isPending(_ operation: String) -> Bool {
        if pendingOperations.contains(operation) {
            return true
        }
        guard !operation.isEmpty else { return false }
        return pendingOperations.contains { $0.hasPrefix("\(operation):") }
    }

    @discardableResult
    func pair(
        server: String,
        code: String,
        deviceName: String,
        attemptID: String = UUID().uuidString
    ) async -> Bool {
        let operation = "pair"
        guard beginOperation(operation) else { return false }
        defer { endOperation(operation) }

        let previousConnectionState = isConnected
        do {
            let normalizedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
            let isEightASCIIDigits = normalizedCode.utf8.count == 8
                && normalizedCode.utf8.allSatisfy { (48...57).contains($0) }
            guard isEightASCIIDigits else {
                throw RemoteError.message("请输入 Mac Agent 显示的 8 位配对码。")
            }
            let normalizedDeviceName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...80).contains(normalizedDeviceName.count) else {
                throw RemoteError.message("设备名称必须包含 1 到 80 个字符。")
            }

            let url = try APIClient.validatedBaseURL(server)
            struct Request: Codable {
                let code: String
                let deviceName: String
                let attemptId: String
            }
            let pairingClient = pairingClientOverride ?? APIClient(baseURL: url, token: nil)
            let response: PairResponse = try await pairingClient.request(
                "/api/v1/pair",
                method: "POST",
                body: Request(
                    code: normalizedCode,
                    deviceName: normalizedDeviceName,
                    attemptId: attemptID
                ),
                timeout: 12
            )

            try Keychain.save(response.token, key: "ccswitch.remote.token")
            invalidateRefresh()
            clearCachedConnection()
            clearRemoteData()
            baseURL = url.absoluteString
            hostName = response.hostName
            currentDeviceID = response.deviceId
            UserDefaults.standard.set(baseURL, forKey: "remote.baseURL")
            UserDefaults.standard.set(hostName, forKey: "remote.hostName")
            UserDefaults.standard.set(response.deviceId, forKey: "remote.deviceId")
            isConnected = true
            confirmationMessage = "已连接到 \(response.hostName)"
            Task { await refresh() }
            return true
        } catch {
            isConnected = previousConnectionState
            present(error, markOffline: !previousConnectionState)
            return false
        }
    }

    @discardableResult
    func refresh() async -> Bool {
        if let refreshTask {
            let completed = await refreshTask.value
            return completed && !Task.isCancelled
        }

        let taskID = UUID()
        let generation = connectionGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return false }
            return await self.performRefresh(taskID: taskID, connectionGeneration: generation)
        }
        refreshTaskID = taskID
        refreshTask = task
        let completed = await task.value
        if refreshTaskID == taskID {
            refreshTask = nil
            refreshTaskID = nil
        }
        return completed && !Task.isCancelled
    }

    @discardableResult
    func refreshPairedDevices() async -> Bool {
        if let pairedDeviceRefreshTask,
           pairedDeviceRefreshContext?.connectionGeneration == connectionGeneration,
           pairedDeviceRefreshContext?.deviceMutationRevision == pairedDeviceMutationRevision {
            let completed = await pairedDeviceRefreshTask.value
            return completed && !Task.isCancelled
        }

        cancelPairedDeviceRefresh()
        let context = PairedDeviceRefreshContext(
            id: UUID(),
            connectionGeneration: connectionGeneration,
            deviceMutationRevision: pairedDeviceMutationRevision
        )
        let task = Task { @MainActor [weak self] in
            guard let self else { return false }
            return await self.performPairedDeviceRefresh(context)
        }
        pairedDeviceRefreshContext = context
        pairedDeviceRefreshTask = task
        let completed = await task.value
        if pairedDeviceRefreshContext == context {
            pairedDeviceRefreshTask = nil
            pairedDeviceRefreshContext = nil
        }
        return completed && !Task.isCancelled
    }

    private func performPairedDeviceRefresh(_ context: PairedDeviceRefreshContext) async -> Bool {
        guard pairedDeviceRefreshContext == context,
              connectionGeneration == context.connectionGeneration else {
            return false
        }
        let operation = "devices:refresh:\(context.id.uuidString)"
        guard beginOperation(operation) else { return false }
        defer { endOperation(operation) }

        do {
            let client = try authenticatedClient()
            let devices: [PairedDevice] = try await client.request("/api/v1/devices")
            try checkCurrentPairedDeviceRefresh(context)
            applyPairedDevices(devices)
            markConnectedAndUpdated()
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard pairedDeviceRefreshContext == context,
                  connectionGeneration == context.connectionGeneration,
                  pairedDeviceMutationRevision == context.deviceMutationRevision else {
                return false
            }
            pairedDevicesAreFresh = false
            present(error)
            return false
        }
    }

    private func performRefresh(taskID: UUID, connectionGeneration: UInt64) async -> Bool {
        guard refreshTaskID == taskID, self.connectionGeneration == connectionGeneration else {
            return false
        }
        let operation = "refresh:\(taskID.uuidString)"
        guard beginOperation(operation, loading: true) else { return false }
        defer { endOperation(operation) }
        let deviceMutationRevisionAtStart = pairedDeviceMutationRevision

        do {
            let client = try authenticatedClient()
            async let statusResult: FetchResult<SystemStatus> = captureResult {
                try await client.request("/api/v1/status")
            }
            async let appsResult: FetchResult<[RemoteApp]> = captureResult {
                try await client.request("/api/v1/apps")
            }

            let (fetchedStatus, fetchedApps) = try await (statusResult, appsResult)
            try checkCurrentRefresh(taskID, connectionGeneration: connectionGeneration)
            var firstError: Error?
            var receivedResponse = false

            switch fetchedStatus {
            case .success(let value):
                let resolvedStatus = resolvedRemoteStatus(
                    value,
                    requestedAtMutationRevision: deviceMutationRevisionAtStart
                )
                status = resolvedStatus
                statusIsFresh = true
                hostName = resolvedStatus.hostName
                UserDefaults.standard.set(hostName, forKey: "remote.hostName")
                cache(resolvedStatus, key: "remote.cache.status")
                receivedResponse = true
            case .failure(let error):
                statusIsFresh = false
                firstError = error
            }

            switch fetchedApps {
            case .success(let value):
                apps = value
                cache(value, key: "remote.cache.apps")
                if !value.contains(where: { $0.id == selectedApp }), let first = value.first {
                    selectedApp = first.id
                }
                receivedResponse = true
            case .failure(let error):
                firstError = firstError ?? error
            }

            if receivedResponse {
                markConnectedAndUpdated()
                try await loadSelectedAppData(
                    for: selectedApp,
                    operationID: taskID,
                    directContext: nil,
                    reportErrors: firstError == nil,
                    clearError: false
                )
                try checkCurrentRefresh(taskID, connectionGeneration: connectionGeneration)
                var overviewError: Error?
                for app in apps where app.id != selectedApp {
                    try checkCurrentRefresh(taskID, connectionGeneration: connectionGeneration)
                    let appError = try await loadOverviewData(for: app.id, client: client)
                    try checkCurrentRefresh(taskID, connectionGeneration: connectionGeneration)
                    overviewError = overviewError ?? appError
                }
                if firstError == nil, errorMessage == nil, let overviewError {
                    present(overviewError, markOffline: false)
                }
            }
            if let firstError {
                present(firstError, markOffline: !receivedResponse)
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard refreshTaskID == taskID, self.connectionGeneration == connectionGeneration else {
                return false
            }
            statusIsFresh = false
            present(error)
            return true
        }
    }

    @discardableResult
    func refreshApp() async -> Bool {
        let appID = selectedApp
        if let appRefreshTask, appRefreshContext?.appID == appID {
            let completed = await appRefreshTask.value
            return completed && !Task.isCancelled
        }

        cancelAppRefresh()
        let context = AppRefreshContext(
            id: UUID(),
            appID: appID,
            connectionGeneration: connectionGeneration
        )
        let task = Task { @MainActor [weak self] in
            guard let self else { return false }
            return await self.performAppRefresh(context)
        }
        appRefreshContext = context
        appRefreshTask = task
        let completed = await task.value
        if appRefreshContext == context {
            appRefreshTask = nil
            appRefreshContext = nil
        }
        return completed && !Task.isCancelled
    }

    func providers(for appID: String) -> [Provider] {
        providerSnapshotsByApp[appID] ?? (selectedApp == appID ? providers : [])
    }

    func currentProvider(for appID: String) -> Provider? {
        let appProviders = providers(for: appID)
        if let active = appProviders.first(where: \.active) {
            return active
        }
        guard let providerID = status?.connectedApps.first(where: { $0.id == appID })?.currentProviderId else {
            return nil
        }
        return appProviders.first(where: { $0.id == providerID })
    }

    func refreshHomeApp(_ app: RemoteApp) async {
        let appID = app.id
        let operation = "home:\(appID)"
        guard beginOperation(operation) else { return }
        defer { endOperation(operation) }
        let generation = connectionGeneration

        do {
            let client = try authenticatedClient()
            let latestProviders: [Provider] = try await client.request(
                APIClient.path("api", "v1", "apps", appID, "providers")
            )
            guard connectionGeneration == generation else { return }
            applyProviders(latestProviders, for: appID)

            guard let activeProvider = currentProvider(for: appID) else {
                throw RemoteError.message("\(app.name) 尚未检测到当前供应商，请在供应商页面确认配置。")
            }
            let usage: UsageSnapshot = try await client.request(
                APIClient.path(
                    "api", "v1", "apps", appID, "providers", activeProvider.id, "usage", "refresh"
                ),
                method: "POST",
                timeout: 45
            )
            guard connectionGeneration == generation else { return }
            updateProvider(activeProvider.id, for: appID) { $0.replacing(usage: usage) }
            markConnectedAndUpdated()
            confirmationMessage = "已更新 \(app.name) 的额度"
        } catch {
            guard connectionGeneration == generation else { return }
            present(error)
        }
    }

    func switchProvider(_ provider: Provider) async {
        let operation = "switch:\(provider.id)"
        guard beginOperation(operation) else { return }
        defer { endOperation(operation) }

        let generation = connectionGeneration
        let appID = selectedApp
        do {
            guard provider.enabled else {
                throw RemoteError.message("该供应商已停用，无法切换。")
            }
            let client = try authenticatedClient()
            let response: SwitchResponse = try await client.request(
                APIClient.path("api", "v1", "apps", appID, "providers", provider.id, "switch"),
                method: "POST"
            )
            guard connectionGeneration == generation else { return }
            guard response.success else {
                throw RemoteError.server("Mac Agent 未能确认供应商切换，请刷新后重试。")
            }

            let updatedProviders = providers(for: appID).map {
                $0.replacing(active: $0.id == response.currentProvider)
            }
            persistProviders(updatedProviders, for: appID)
            if selectedApp == appID {
                failover = failover?.replacing(currentProvider: response.currentProvider)
                if let failover {
                    failoverSnapshotsByApp[appID] = failover
                }
                cacheSelectedAppData()
            }
            status = status?.replacingCurrentProvider(for: appID, with: response.currentProvider)
            cache(status, key: "remote.cache.status")
            markConnectedAndUpdated()
            confirmationMessage = "已切换到 \(provider.name)"
        } catch {
            guard connectionGeneration == generation else { return }
            present(error)
        }
    }

    func refreshUsage(_ provider: Provider) async {
        let operation = "usage:\(provider.id)"
        guard beginOperation(operation) else { return }
        defer { endOperation(operation) }

        let generation = connectionGeneration
        let appID = selectedApp
        do {
            let client = try authenticatedClient()
            let usage: UsageSnapshot = try await client.request(
                APIClient.path("api", "v1", "apps", appID, "providers", provider.id, "usage", "refresh"),
                method: "POST",
                timeout: 45
            )
            guard connectionGeneration == generation else { return }
            updateProvider(provider.id, for: appID) { $0.replacing(usage: usage) }
            markConnectedAndUpdated()
            confirmationMessage = "已更新 \(provider.name) 的额度"
        } catch {
            guard connectionGeneration == generation else { return }
            present(error)
        }
    }

    func refreshAllUsage() async {
        let operation = "usage:all"
        guard beginOperation(operation) else { return }
        defer { endOperation(operation) }
        let generation = connectionGeneration

        do {
            let client = try authenticatedClient()
            let response: RefreshAllResponse = try await client.request(
                "/api/v1/providers/usage/refresh-all",
                method: "POST",
                timeout: 120
            )
            guard connectionGeneration == generation else { return }
            applyUsageResults(response.results)
            markConnectedAndUpdated()
            confirmationMessage = "全部供应商额度已刷新"
        } catch {
            guard connectionGeneration == generation else { return }
            present(error)
        }
    }

    func checkHealth(_ provider: Provider) async {
        let operation = "health:\(provider.id)"
        guard beginOperation(operation) else { return }
        defer { endOperation(operation) }

        let generation = connectionGeneration
        let appID = selectedApp
        do {
            let client = try authenticatedClient()
            let health: HealthSnapshot = try await client.request(
                APIClient.path("api", "v1", "apps", appID, "providers", provider.id, "health", "check"),
                method: "POST",
                timeout: 45
            )
            guard connectionGeneration == generation else { return }
            updateProvider(provider.id, for: appID) { $0.replacing(health: health) }
            if selectedApp == appID, let currentFailover = failover {
                let queue = currentFailover.queue.map { item in
                    item.providerId == provider.id ? item.replacingHealth(health) : item
                }
                failover = currentFailover.replacing(queue: queue)
                cacheSelectedAppData()
            }
            markConnectedAndUpdated()
            confirmationMessage = "已完成 \(provider.name) 健康检查"
        } catch {
            guard connectionGeneration == generation else { return }
            present(error)
        }
    }

    func checkAllHealth() async {
        let operation = "health:all"
        guard beginOperation(operation) else { return }
        defer { endOperation(operation) }

        let generation = connectionGeneration
        let appID = selectedApp
        do {
            let client = try authenticatedClient()
            let _: [Provider] = try await client.request(
                "/api/v1/providers/health/check",
                method: "POST",
                timeout: 120
            )
            guard connectionGeneration == generation else { return }
            let latestProviders: [Provider] = try await client.request(
                APIClient.path("api", "v1", "apps", appID, "providers")
            )
            guard connectionGeneration == generation else { return }
            applyProviders(latestProviders, for: appID)
            markConnectedAndUpdated()
            confirmationMessage = "全部供应商健康检查已完成"
        } catch {
            guard connectionGeneration == generation else { return }
            present(error)
        }
    }

    func setFailover(_ enabled: Bool) async {
        let operation = "failover"
        guard beginOperation(operation) else { return }
        defer { endOperation(operation) }

        let generation = connectionGeneration
        let appID = selectedApp
        let previous = failover
        let deviceMutationRevisionAtStart = pairedDeviceMutationRevision
        if selectedApp == appID {
            failover = previous?.replacing(enabled: enabled)
            cacheSelectedAppData()
        }

        do {
            let client = try authenticatedClient()
            struct Enable: Codable { let enableWithPrerequisites: Bool }
            let action = enabled ? "enable" : "disable"
            let response: FailoverStatus = try await client.request(
                APIClient.path("api", "v1", "apps", appID, "failover", action),
                method: "POST",
                body: enabled ? Enable(enableWithPrerequisites: true) : nil
            )
            guard connectionGeneration == generation else { return }
            if selectedApp == appID {
                failover = response
                cacheSelectedAppData()
            }
            if let proxy = status?.proxy, proxy.running != response.proxyEnabled {
                status = status?.replacingProxy(with: ProxyStatus(
                    running: response.proxyEnabled,
                    runtimeState: proxy.runtimeState,
                    address: proxy.address,
                    port: proxy.port,
                    activeConnections: proxy.activeConnections,
                    totalRequests: proxy.totalRequests,
                    successRequests: proxy.successRequests,
                    failedRequests: proxy.failedRequests,
                    uptimeSeconds: proxy.uptimeSeconds,
                    currentProvider: proxy.currentProvider,
                    lastError: proxy.lastError,
                    failoverCount: proxy.failoverCount
                ))
            }
            if response.takeoverEnabled {
                status = status?.replacingTakeoverActive(with: true)
            }
            if let latestStatus: SystemStatus = try? await client.request("/api/v1/status", timeout: 3) {
                guard connectionGeneration == generation else { return }
                status = resolvedRemoteStatus(
                    latestStatus,
                    requestedAtMutationRevision: deviceMutationRevisionAtStart
                )
            }
            guard connectionGeneration == generation else { return }
            cache(status, key: "remote.cache.status")
            markConnectedAndUpdated()
            confirmationMessage = enabled ? "自动故障转移已开启" : "自动故障转移已关闭"
        } catch {
            guard connectionGeneration == generation else { return }
            if selectedApp == appID {
                failover = previous
                cacheSelectedAppData()
            }
            present(error)
        }
    }

    func proxy(_ start: Bool) async {
        let operation = "proxy"
        guard beginOperation(operation) else { return }
        defer { endOperation(operation) }
        let generation = connectionGeneration
        let deviceMutationRevisionAtStart = pairedDeviceMutationRevision

        do {
            let client = try authenticatedClient()
            let proxy: ProxyStatus = try await client.request(
                "/api/v1/proxy/\(start ? "start" : "stop")",
                method: "POST"
            )
            guard connectionGeneration == generation else { return }
            status = status?.replacingProxy(with: proxy)
            cache(status, key: "remote.cache.status")

            let appID = selectedApp
            async let failoverResult: FailoverStatus? = try? client.request(
                APIClient.path("api", "v1", "apps", appID, "failover"),
                timeout: 3
            )
            async let statusResult: SystemStatus? = try? client.request("/api/v1/status", timeout: 3)
            let (latestFailover, latestStatus) = await (failoverResult, statusResult)
            guard connectionGeneration == generation else { return }
            if let latestFailover, selectedApp == appID {
                failover = latestFailover
                cacheSelectedAppData()
            }
            if let latestStatus {
                status = resolvedRemoteStatus(
                    latestStatus,
                    requestedAtMutationRevision: deviceMutationRevisionAtStart
                )
            }
            cache(status, key: "remote.cache.status")
            markConnectedAndUpdated()
            confirmationMessage = proxy.running ? "本地代理已启动" : "本地代理已停止"
        } catch {
            guard connectionGeneration == generation else { return }
            present(error)
        }
    }

    func moveQueue(from offsets: IndexSet, to destination: Int) async {
        guard let current = failover else {
            errorMessage = "尚未取得故障转移状态，请先刷新。"
            return
        }
        var updated = current.queue
        let validOffsets = offsets.filter { updated.indices.contains($0) }.sorted()
        guard !validOffsets.isEmpty else { return }
        let movingItems = validOffsets.map { updated[$0] }
        for index in validOffsets.reversed() {
            updated.remove(at: index)
        }
        let removedBeforeDestination = validOffsets.filter { $0 < destination }.count
        let insertionIndex = min(max(destination - removedBeforeDestination, 0), updated.count)
        updated.insert(contentsOf: movingItems, at: insertionIndex)
        await updateQueue(updated.map(\.providerId), optimisticQueue: updated)
    }

    func removeQueue(at offsets: IndexSet) async {
        guard let current = failover else {
            errorMessage = "尚未取得故障转移状态，请先刷新。"
            return
        }
        var updated = current.queue
        let validOffsets = offsets.filter { updated.indices.contains($0) }.sorted(by: >)
        guard !validOffsets.isEmpty else { return }
        for index in validOffsets {
            updated.remove(at: index)
        }
        await updateQueue(updated.map(\.providerId), optimisticQueue: updated)
    }

    func addQueueProvider(_ provider: Provider) async {
        guard let current = failover else {
            errorMessage = "尚未取得故障转移状态，请先刷新。"
            return
        }
        guard !current.queue.contains(where: { $0.providerId == provider.id }) else {
            errorMessage = "该供应商已在故障转移队列中。"
            return
        }
        let item = FailoverQueueItem(
            providerId: provider.id,
            providerName: provider.name,
            priority: current.queue.count + 1,
            health: provider.health
        )
        let updated = current.queue + [item]
        await updateQueue(updated.map(\.providerId), optimisticQueue: updated)
    }

    @discardableResult
    func revokePairedDevice(_ device: PairedDevice) async -> Bool {
        guard pairedDevicesAreFresh,
              pairedDevices.contains(where: isCurrentDevice) else {
            errorMessage = "无法安全识别当前 iPhone，请先更新 Mac Agent 并刷新设备列表。"
            confirmationMessage = nil
            return false
        }
        guard !isCurrentDevice(device) else {
            errorMessage = "不能从设备列表撤销当前 iPhone。请使用设置页底部的“撤销此设备并移除 Mac”。"
            confirmationMessage = nil
            return false
        }

        let operation = "device:\(device.id)"
        guard beginOperation(operation) else { return false }
        defer { endOperation(operation) }
        let generation = connectionGeneration

        do {
            let client = try authenticatedClient()
            try await client.requestNoContent(
                APIClient.path("api", "v1", "devices", device.id)
            )
            guard connectionGeneration == generation else { return false }
            pairedDevices.removeAll { $0.id == device.id }
            syncPairedDeviceCount(recordsMutation: true)
            markConnectedAndUpdated()
            confirmationMessage = "已撤销 \(device.name) 的访问授权"
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard connectionGeneration == generation else { return false }
            present(error)
            return false
        }
    }

    @discardableResult
    func revokeOtherPairedDevices() async -> Bool {
        let operation = "devices:others"
        guard beginOperation(operation) else { return false }
        defer { endOperation(operation) }
        let generation = connectionGeneration
        do {
            let client = try authenticatedClient()
            let response: RevokeOtherDevicesResponse = try await client.request(
                "/api/v1/devices/others",
                method: "DELETE",
                notFoundMessage: Self.deviceManagementUpdateMessage
            )
            guard connectionGeneration == generation else { return false }

            pairedDevices.removeAll { !isCurrentDevice($0) }
            pairedDevicesAreFresh = !pairedDevices.isEmpty
            // 服务端接口的原子契约是“只保留当前请求者”。即使首页状态是旧缓存，
            // 成功响应后授权数也必然为 1，不能用陈旧计数做减法。
            syncPairedDeviceCount(1, recordsMutation: true)
            markConnectedAndUpdated()
            confirmationMessage = response.revokedCount > 0
                ? "已撤销 \(response.revokedCount) 条旧设备授权"
                : "没有需要撤销的其他授权"

            guard !Task.isCancelled else { return true }

            do {
                let latest: [PairedDevice] = try await client.request("/api/v1/devices")
                guard connectionGeneration == generation else { return false }
                applyPairedDevices(latest)
                markConnectedAndUpdated()
            } catch is CancellationError {
                return true
            } catch {
                guard connectionGeneration == generation else { return false }
                pairedDevicesAreFresh = false
                errorMessage = "已撤销 \(response.revokedCount) 条旧设备授权，但列表刷新失败，请稍后下拉刷新。"
                confirmationMessage = nil
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard connectionGeneration == generation else { return false }
            present(error)
            return false
        }
    }

    @discardableResult
    func revokeCurrentDeviceAndRemoveMac() async -> Bool {
        let operation = "device:current"
        guard beginOperation(operation) else { return false }
        defer { endOperation(operation) }
        let generation = connectionGeneration

        do {
            let client = try authenticatedClient()
            try await client.requestNoContent(
                "/api/v1/devices/current",
                notFoundMessage: Self.deviceManagementUpdateMessage
            )
            guard connectionGeneration == generation else { return false }
            guard removeMacLocally() else {
                errorMessage = "远端授权已撤销，但无法删除此 iPhone 的钥匙串凭据，请重试本机移除。"
                return false
            }
            confirmationMessage = "此 iPhone 的远端授权已撤销，Mac 已移除"
            return true
        } catch is CancellationError {
            return false
        } catch let error as RemoteError {
            guard connectionGeneration == generation else { return false }
            if case .remoteUnauthorized = error {
                // DELETE 可能已在 Agent 提交，但 204 在传输途中丢失。再次尝试时
                // 401 已足以证明这个远端授权不存在，可安全清理本机失效凭据。
                guard removeMacLocally() else {
                    errorMessage = "远端授权已失效，但无法删除此 iPhone 的钥匙串凭据，请重试本机移除。"
                    return false
                }
                confirmationMessage = "此 iPhone 的远端授权已失效，Mac 已移除"
                return true
            }
            present(error)
            return false
        } catch {
            guard connectionGeneration == generation else { return false }
            present(error)
            return false
        }
    }

    func setBiometrics(_ enabled: Bool) async {
        guard enabled != requireBiometrics else { return }
        errorMessage = nil
        confirmationMessage = nil

        if enabled {
            let authenticated = await authenticate(reason: "验证身份以开启 CC Switch Remote 的 Face ID 保护")
            guard authenticated else {
                requireBiometrics = false
                isUnlocked = true
                UserDefaults.standard.set(false, forKey: "remote.requireBiometrics")
                return
            }
            requireBiometrics = true
            isUnlocked = true
            UserDefaults.standard.set(true, forKey: "remote.requireBiometrics")
            confirmationMessage = "Face ID 保护已开启"
        } else {
            requireBiometrics = false
            isUnlocked = true
            UserDefaults.standard.set(false, forKey: "remote.requireBiometrics")
            confirmationMessage = "Face ID 保护已关闭"
        }
    }

    func lockIfNeeded() {
        if requireBiometrics { isUnlocked = false }
    }

    func unlock() async {
        guard requireBiometrics else {
            isUnlocked = true
            return
        }
        guard !isPending("unlock") else { return }
        pendingOperations.insert("unlock")
        defer { pendingOperations.remove("unlock") }
        isUnlocked = await authenticate(reason: "解锁 CC Switch Remote")
    }

    @discardableResult
    func removeMacLocally() -> Bool {
        guard Keychain.delete("ccswitch.remote.token") else {
            errorMessage = "无法从 iPhone 钥匙串删除配对凭据，请稍后重试。"
            confirmationMessage = nil
            return false
        }
        errorMessage = nil
        invalidateRefresh()
        clearCachedConnection()
        clearRemoteData()
        baseURL = ""
        hostName = "Mac"
        currentDeviceID = nil
        isConnected = false
        lastUpdatedAt = nil
        confirmationMessage = nil
        UserDefaults.standard.removeObject(forKey: "remote.baseURL")
        UserDefaults.standard.removeObject(forKey: "remote.hostName")
        UserDefaults.standard.removeObject(forKey: "remote.deviceId")
        UserDefaults.standard.removeObject(forKey: "remote.lastUpdatedAt")
        return true
    }

    private func performAppRefresh(_ context: AppRefreshContext) async -> Bool {
        do {
            try checkCurrentAppRefresh(context)
            try await loadSelectedAppData(
                for: context.appID,
                operationID: context.id,
                directContext: context,
                reportErrors: true,
                clearError: true
            )
            try checkCurrentAppRefresh(context)
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard appRefreshContext == context,
                  connectionGeneration == context.connectionGeneration else {
                return false
            }
            present(error)
            return true
        }
    }

    private func loadSelectedAppData(
        for appID: String,
        operationID: UUID,
        directContext: AppRefreshContext?,
        reportErrors: Bool,
        clearError: Bool
    ) async throws {
        if let directContext {
            try checkCurrentAppRefresh(directContext)
        } else {
            try Task.checkCancellation()
        }
        showCachedData(for: appID)
        let operation = "app:\(appID):\(operationID.uuidString)"
        guard beginOperation(operation, loading: true, clearError: clearError) else { return }
        defer { endOperation(operation) }

        do {
            let client = try authenticatedClient()
            async let providersResult: FetchResult<[Provider]> = captureResult {
                try await client.request(APIClient.path("api", "v1", "apps", appID, "providers"))
            }
            async let failoverResult: FetchResult<FailoverStatus> = captureResult {
                try await client.request(APIClient.path("api", "v1", "apps", appID, "failover"))
            }
            async let eventsResult: FetchResult<[FailoverEvent]> = captureResult {
                try await client.request(APIClient.path("api", "v1", "apps", appID, "failover", "events"))
            }

            let (fetchedProviders, fetchedFailover, fetchedEvents) = try await (
                providersResult,
                failoverResult,
                eventsResult
            )
            if let directContext {
                try checkCurrentAppRefresh(directContext)
            } else {
                try Task.checkCancellation()
            }
            var firstError: Error?
            var receivedResponse = false

            switch fetchedProviders {
            case .success(let value):
                applyProviders(value, for: appID)
                receivedResponse = true
            case .failure(let error):
                providerSnapshotsAreFresh[appID] = false
                firstError = error
            }
            switch fetchedFailover {
            case .success(let value):
                persistFailover(value, for: appID, fresh: true)
                receivedResponse = true
            case .failure(let error):
                failoverSnapshotsAreFresh[appID] = false
                firstError = firstError ?? error
            }
            switch fetchedEvents {
            case .success(let value):
                persistEvents(value, for: appID, fresh: true)
                receivedResponse = true
            case .failure(let error):
                eventSnapshotsAreFresh[appID] = false
                firstError = firstError ?? error
            }

            if receivedResponse { markConnectedAndUpdated() }
            if reportErrors, let firstError {
                present(firstError, markOffline: !receivedResponse)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let directContext {
                try checkCurrentAppRefresh(directContext)
            }
            if reportErrors { present(error) }
        }
    }

    private func loadOverviewData(for appID: String, client: APIClient) async throws -> Error? {
        async let providersResult: FetchResult<[Provider]> = captureResult {
            try await client.request(APIClient.path("api", "v1", "apps", appID, "providers"))
        }
        async let failoverResult: FetchResult<FailoverStatus> = captureResult {
            try await client.request(APIClient.path("api", "v1", "apps", appID, "failover"))
        }
        async let eventsResult: FetchResult<[FailoverEvent]> = captureResult {
            try await client.request(APIClient.path("api", "v1", "apps", appID, "failover", "events"))
        }

        let (fetchedProviders, fetchedFailover, fetchedEvents) = try await (
            providersResult,
            failoverResult,
            eventsResult
        )
        try Task.checkCancellation()
        var firstError: Error?
        switch fetchedProviders {
        case .success(let value):
            applyProviders(value, for: appID)
        case .failure(let error):
            providerSnapshotsAreFresh[appID] = false
            firstError = error
        }
        switch fetchedFailover {
        case .success(let value):
            persistFailover(value, for: appID, fresh: true)
        case .failure(let error):
            failoverSnapshotsAreFresh[appID] = false
            firstError = firstError ?? error
        }
        switch fetchedEvents {
        case .success(let value):
            persistEvents(value, for: appID, fresh: true)
        case .failure(let error):
            eventSnapshotsAreFresh[appID] = false
            firstError = firstError ?? error
        }
        return firstError
    }

    private func updateQueue(_ providerIds: [String], optimisticQueue: [FailoverQueueItem]) async {
        let operation = "queue"
        guard beginOperation(operation) else { return }
        defer { endOperation(operation) }

        let generation = connectionGeneration
        let appID = selectedApp
        let previous = failover
        if selectedApp == appID {
            failover = previous?.replacing(queue: optimisticQueue)
            cacheSelectedAppData()
        }

        do {
            let client = try authenticatedClient()
            struct Request: Codable { let providerIds: [String] }
            let queue: [FailoverQueueItem] = try await client.request(
                APIClient.path("api", "v1", "apps", appID, "failover", "queue"),
                method: "PUT",
                body: Request(providerIds: providerIds)
            )
            guard connectionGeneration == generation else { return }
            if selectedApp == appID {
                failover = failover?.replacing(queue: queue)
                cacheSelectedAppData()
            }
            markConnectedAndUpdated()
            confirmationMessage = "故障转移队列已保存"
        } catch {
            guard connectionGeneration == generation else { return }
            if selectedApp == appID {
                failover = previous
                cacheSelectedAppData()
            }
            present(error)
        }
    }

    private func authenticatedClient() throws -> APIClient {
        if let clientOverride { return clientOverride }
        guard !baseURL.isEmpty else {
            throw RemoteError.authentication("尚未配对 Mac，请先完成配对。")
        }
        guard let token, !token.isEmpty else {
            throw RemoteError.authentication("配对凭据不存在，请重新配对这台 Mac。")
        }
        let url = try APIClient.validatedBaseURL(baseURL)
        return APIClient(baseURL: url, token: token)
    }

    private func checkCurrentRefresh(_ taskID: UUID, connectionGeneration: UInt64) throws {
        guard refreshTaskID == taskID,
              self.connectionGeneration == connectionGeneration else {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    private func checkCurrentAppRefresh(_ context: AppRefreshContext) throws {
        guard appRefreshContext == context,
              connectionGeneration == context.connectionGeneration,
              selectedApp == context.appID else {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    private func checkCurrentPairedDeviceRefresh(_ context: PairedDeviceRefreshContext) throws {
        guard pairedDeviceRefreshContext == context,
              connectionGeneration == context.connectionGeneration,
              pairedDeviceMutationRevision == context.deviceMutationRevision else {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    private func cancelAppRefresh() {
        let task = appRefreshTask
        appRefreshTask = nil
        appRefreshContext = nil
        task?.cancel()
    }

    private func cancelPairedDeviceRefresh() {
        let task = pairedDeviceRefreshTask
        pairedDeviceRefreshTask = nil
        pairedDeviceRefreshContext = nil
        task?.cancel()
    }

    private func invalidateRefresh() {
        connectionGeneration &+= 1
        let task = refreshTask
        refreshTask = nil
        refreshTaskID = nil
        task?.cancel()
        cancelAppRefresh()
        cancelPairedDeviceRefresh()
    }

    @discardableResult
    private func beginOperation(
        _ operation: String,
        loading: Bool = false,
        clearError: Bool = true
    ) -> Bool {
        guard !pendingOperations.contains(operation) else { return false }
        pendingOperations.insert(operation)
        if loading {
            loadingOperations.insert(operation)
            isLoading = true
        }
        if clearError { errorMessage = nil }
        confirmationMessage = nil
        return true
    }

    private func endOperation(_ operation: String) {
        pendingOperations.remove(operation)
        loadingOperations.remove(operation)
        isLoading = !loadingOperations.isEmpty
    }

    private func present(_ error: Error, markOffline: Bool = true) {
        if error is CancellationError {
            return
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return
        }
        errorMessage = error.localizedDescription
        confirmationMessage = nil
        if markOffline, let remoteError = error as? RemoteError, remoteError.marksConnectionOffline {
            isConnected = false
        }
    }

    private func markConnectedAndUpdated() {
        isConnected = true
        lastUpdatedAt = Date()
        UserDefaults.standard.set(lastUpdatedAt, forKey: "remote.lastUpdatedAt")
    }

    private func applyPairedDevices(_ value: [PairedDevice]) {
        if let serverCurrentID = value.first(where: \.isCurrent)?.id {
            currentDeviceID = serverCurrentID
            UserDefaults.standard.set(serverCurrentID, forKey: "remote.deviceId")
        }
        let localCurrentID = currentDeviceID
        pairedDevices = value
            .map { device in
                guard !device.isCurrent, device.id == localCurrentID else { return device }
                return PairedDevice(
                    id: device.id,
                    name: device.name,
                    pairedAt: device.pairedAt,
                    lastSeen: device.lastSeen,
                    isCurrent: true
                )
            }
            .sorted { left, right in
                if left.isCurrent != right.isCurrent { return left.isCurrent }
                let leftActivity = left.lastSeen ?? left.pairedAt
                let rightActivity = right.lastSeen ?? right.pairedAt
                if leftActivity != rightActivity { return leftActivity > rightActivity }
                return left.name.localizedStandardCompare(right.name) == .orderedAscending
            }
        pairedDevicesAreFresh = true
        syncPairedDeviceCount()
    }

    private func isCurrentDevice(_ device: PairedDevice) -> Bool {
        device.isCurrent || (currentDeviceID != nil && device.id == currentDeviceID)
    }

    private func resolvedRemoteStatus(
        _ value: SystemStatus,
        requestedAtMutationRevision: UInt64
    ) -> SystemStatus {
        guard requestedAtMutationRevision != pairedDeviceMutationRevision else {
            knownPairedDeviceCount = value.connectedDevices
            return value
        }
        if let knownPairedDeviceCount {
            return value.replacingConnectedDevices(with: knownPairedDeviceCount)
        }
        if let currentCount = status?.connectedDevices {
            knownPairedDeviceCount = currentCount
            return value.replacingConnectedDevices(with: currentCount)
        }
        return value
    }

    private func syncPairedDeviceCount(
        _ count: Int? = nil,
        recordsMutation: Bool = false
    ) {
        let resolvedCount = count ?? pairedDevices.count
        knownPairedDeviceCount = resolvedCount
        if recordsMutation {
            pairedDeviceMutationRevision &+= 1
        }
        guard let status else { return }
        self.status = status.replacingConnectedDevices(with: resolvedCount)
        cache(self.status, key: "remote.cache.status")
    }

    private func updateProvider(
        _ providerID: String,
        for appID: String,
        transform: (Provider) -> Provider
    ) {
        let updatedProviders = providers(for: appID).map { provider in
            provider.id == providerID ? transform(provider) : provider
        }
        persistProviders(updatedProviders, for: appID)
    }

    private func applyProviders(_ value: [Provider], for appID: String) {
        persistProviders(value, for: appID)
        providerSnapshotsAreFresh[appID] = true
        let now = Date()
        providerSnapshotUpdatedAt[appID] = now
        UserDefaults.standard.set(now, forKey: cacheTimestampKey("providers", appID: appID))
    }

    private func applyUsageResults(_ results: [ProviderRefreshResult]) {
        let grouped = Dictionary(grouping: results, by: \.app)
        for (appID, appResults) in grouped {
            var appProviders: [Provider]
            appProviders = providers(for: appID)
            if appProviders.isEmpty {
                appProviders = cached(cacheKey("providers", appID: appID)) ?? []
            }
            let usageByProvider = Dictionary(
                appResults.map { ($0.providerId, $0.usage) },
                uniquingKeysWith: { _, latest in latest }
            )
            appProviders = appProviders.map { provider in
                guard let usage = usageByProvider[provider.id] else { return provider }
                return provider.replacing(usage: usage)
            }
            persistProviders(appProviders, for: appID)
            providerSnapshotsAreFresh[appID] = true
            let now = Date()
            providerSnapshotUpdatedAt[appID] = now
            UserDefaults.standard.set(now, forKey: cacheTimestampKey("providers", appID: appID))
        }
    }

    private func persistProviders(_ value: [Provider], for appID: String) {
        providerSnapshotsByApp[appID] = value
        cache(value, key: cacheKey("providers", appID: appID))
        if selectedApp == appID { providers = value }
    }

    private func persistFailover(_ value: FailoverStatus, for appID: String, fresh: Bool) {
        failoverSnapshotsByApp[appID] = value
        failoverSnapshotsAreFresh[appID] = fresh
        cache(value, key: cacheKey("failover", appID: appID))
        if fresh {
            let now = Date()
            failoverSnapshotUpdatedAt[appID] = now
            UserDefaults.standard.set(now, forKey: cacheTimestampKey("failover", appID: appID))
        }
        if selectedApp == appID { failover = value }
    }

    private func persistEvents(_ value: [FailoverEvent], for appID: String, fresh: Bool) {
        eventsByApp[appID] = value
        eventSnapshotsAreFresh[appID] = fresh
        cache(value, key: cacheKey("events", appID: appID))
        if fresh {
            let now = Date()
            eventSnapshotUpdatedAt[appID] = now
            UserDefaults.standard.set(now, forKey: cacheTimestampKey("events", appID: appID))
        }
        if selectedApp == appID { events = value }
    }

    private func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        context.localizedCancelTitle = "取消"
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &policyError) else {
            errorMessage = biometricMessage(for: policyError)
            return false
        }
        do {
            return try await context.evaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics,
                localizedReason: reason
            )
        } catch {
            errorMessage = biometricMessage(for: error as NSError)
            return false
        }
    }

    private func biometricMessage(for error: NSError?) -> String {
        guard let error else { return "此设备暂时无法使用 Face ID。" }
        switch LAError.Code(rawValue: error.code) {
        case .biometryNotAvailable:
            return "此设备不支持或无法使用 Face ID。"
        case .biometryNotEnrolled:
            return "尚未设置 Face ID，请先在系统设置中完成录入。"
        case .biometryLockout:
            return "Face ID 已暂时锁定，请先使用设备密码解锁 iPhone。"
        case .authenticationFailed:
            return "Face ID 验证失败，请重试。"
        case .userCancel, .systemCancel, .appCancel:
            return "Face ID 验证已取消。"
        case .passcodeNotSet:
            return "请先为 iPhone 设置锁屏密码。"
        default:
            return "Face ID 验证失败：\(error.localizedDescription)"
        }
    }

    private func cacheSelectedAppData() {
        let appID = selectedApp
        providerSnapshotsByApp[appID] = providers
        if let failover {
            failoverSnapshotsByApp[appID] = failover
        } else {
            failoverSnapshotsByApp.removeValue(forKey: appID)
        }
        eventsByApp[appID] = events
        cache(providers, key: cacheKey("providers", appID: appID))
        cache(failover, key: cacheKey("failover", appID: appID))
        cache(events, key: cacheKey("events", appID: appID))
    }

    private func showCachedData(for appID: String) {
        guard loadedAppID != appID else { return }
        let cachedProviders = providerSnapshotsByApp[appID]
            ?? cached(cacheKey("providers", appID: appID))
            ?? []
        let cachedFailover = failoverSnapshotsByApp[appID]
            ?? cached(cacheKey("failover", appID: appID))
        let cachedEvents = eventsByApp[appID]
            ?? cached(cacheKey("events", appID: appID))
            ?? []
        providerSnapshotsByApp[appID] = cachedProviders
        if let cachedFailover { failoverSnapshotsByApp[appID] = cachedFailover }
        eventsByApp[appID] = cachedEvents
        providers = cachedProviders
        failover = cachedFailover
        events = cachedEvents
        loadedAppID = appID
    }

    private func cacheKey(_ category: String, appID: String) -> String {
        "remote.cache.\(category).\(appID)"
    }

    private func cacheTimestampKey(_ category: String, appID: String) -> String {
        "remote.cache.updated.\(category).\(appID)"
    }

    private func cache<T: Encodable>(_ value: T?, key: String) {
        guard let value, let data = try? JSONEncoder().encode(value) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    private func loadCache() {
        status = cached("remote.cache.status")
        knownPairedDeviceCount = status?.connectedDevices
        apps = cached("remote.cache.apps") ?? []
        let appIDs = Set(apps.map(\.id) + [selectedApp])
        for appID in appIDs {
            let appProviders: [Provider] = cached(cacheKey("providers", appID: appID)) ?? []
            let appFailover: FailoverStatus? = cached(cacheKey("failover", appID: appID))
            let appEvents: [FailoverEvent] = cached(cacheKey("events", appID: appID)) ?? []
            providerSnapshotsByApp[appID] = appProviders
            if let appFailover { failoverSnapshotsByApp[appID] = appFailover }
            eventsByApp[appID] = appEvents
            providerSnapshotsAreFresh[appID] = false
            failoverSnapshotsAreFresh[appID] = false
            eventSnapshotsAreFresh[appID] = false
            if let date = UserDefaults.standard.object(
                forKey: cacheTimestampKey("providers", appID: appID)
            ) as? Date {
                providerSnapshotUpdatedAt[appID] = date
            }
            if let date = UserDefaults.standard.object(
                forKey: cacheTimestampKey("failover", appID: appID)
            ) as? Date {
                failoverSnapshotUpdatedAt[appID] = date
            }
            if let date = UserDefaults.standard.object(
                forKey: cacheTimestampKey("events", appID: appID)
            ) as? Date {
                eventSnapshotUpdatedAt[appID] = date
            }
        }
        providers = providerSnapshotsByApp[selectedApp] ?? []
        failover = failoverSnapshotsByApp[selectedApp]
        events = eventsByApp[selectedApp] ?? []
    }

    private func cached<T: Decodable>(_ key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func clearCachedConnection() {
        let appIDs = Set(
            apps.map(\.id)
                + Array(providerSnapshotsByApp.keys)
                + Array(failoverSnapshotsByApp.keys)
                + Array(eventsByApp.keys)
                + [selectedApp]
        )
        for appID in appIDs {
            UserDefaults.standard.removeObject(forKey: cacheKey("providers", appID: appID))
            UserDefaults.standard.removeObject(forKey: cacheKey("failover", appID: appID))
            UserDefaults.standard.removeObject(forKey: cacheKey("events", appID: appID))
            UserDefaults.standard.removeObject(forKey: cacheTimestampKey("providers", appID: appID))
            UserDefaults.standard.removeObject(forKey: cacheTimestampKey("failover", appID: appID))
            UserDefaults.standard.removeObject(forKey: cacheTimestampKey("events", appID: appID))
        }
        UserDefaults.standard.removeObject(forKey: "remote.cache.status")
        UserDefaults.standard.removeObject(forKey: "remote.cache.apps")
        UserDefaults.standard.removeObject(forKey: "remote.cache.providers")
        UserDefaults.standard.removeObject(forKey: "remote.cache.failover")
        UserDefaults.standard.removeObject(forKey: "remote.cache.events")
    }

    private func clearRemoteData() {
        status = nil
        knownPairedDeviceCount = nil
        pairedDeviceMutationRevision = 0
        statusIsFresh = false
        apps = []
        providers = []
        failover = nil
        events = []
        pairedDevices = []
        pairedDevicesAreFresh = false
        providerSnapshotsByApp = [:]
        failoverSnapshotsByApp = [:]
        eventsByApp = [:]
        providerSnapshotsAreFresh = [:]
        failoverSnapshotsAreFresh = [:]
        eventSnapshotsAreFresh = [:]
        providerSnapshotUpdatedAt = [:]
        failoverSnapshotUpdatedAt = [:]
        eventSnapshotUpdatedAt = [:]
        loadedAppID = selectedApp
    }
}
