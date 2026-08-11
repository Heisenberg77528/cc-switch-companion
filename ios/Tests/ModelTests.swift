import XCTest
@testable import CCSwitchRemote

final class ModelTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    func testPairResponseAcceptsAgentBaseUrlSpelling() throws {
        let data = Data(#"{"deviceId":"device","token":"token","hostName":"Mac","baseUrl":"http://192.168.1.5:17890","pairedAt":"2026-08-11T00:00:00Z"}"#.utf8)
        let response = try JSONDecoder().decode(PairResponse.self, from: data)

        XCTAssertEqual(response.baseURL, "http://192.168.1.5:17890")
    }

    func testPairedDeviceDefaultsMissingCurrentFlagToFalse() throws {
        let legacy = Data(#"{"id":"legacy","name":"旧 iPhone","pairedAt":"2026-08-11T00:00:00Z","lastSeen":null}"#.utf8)
        let current = Data(#"{"id":"current","name":"iPhone","pairedAt":"2026-08-12T00:00:00Z","lastSeen":"2026-08-12T01:00:00Z","isCurrent":true}"#.utf8)

        XCTAssertFalse(try JSONDecoder().decode(PairedDevice.self, from: legacy).isCurrent)
        XCTAssertTrue(try JSONDecoder().decode(PairedDevice.self, from: current).isCurrent)
    }

    func testKeychainRoundTrip() throws {
        let key = "ccswitch.remote.tests.\(UUID().uuidString)"
        let value = "token-\(UUID().uuidString)"
        defer { Keychain.delete(key) }

        try Keychain.save(value, key: key)
        XCTAssertEqual(Keychain.load(key), value)

        Keychain.delete(key)
        XCTAssertNil(Keychain.load(key))
    }

    func testDecodesProvider() throws {
        let data = Data(#"{"id":"p","name":"Provider","providerType":"custom","enabled":true,"active":true,"notes":null,"usage":{"state":"never","items":[],"lastRefresh":null,"error":null},"health":{"status":"unknown","latencyMs":null,"httpStatus":null,"error":null,"lastCheck":null,"retryCount":null,"model":null,"endpoint":null}}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(Provider.self, from: data).id, "p")
    }

    func testProxyRuntimeStateIsBackwardCompatibleAndRecognizesUnknown() throws {
        let legacy = Data(#"{"running":false,"address":"127.0.0.1","port":15721,"activeConnections":0,"totalRequests":0,"successRequests":0,"failedRequests":0,"uptimeSeconds":0,"currentProvider":null,"lastError":null,"failoverCount":0}"#.utf8)
        let unknown = Data(#"{"running":false,"runtimeState":"unknown","address":"127.0.0.1","port":15721,"activeConnections":0,"totalRequests":0,"successRequests":0,"failedRequests":0,"uptimeSeconds":0,"currentProvider":null,"lastError":null,"failoverCount":0}"#.utf8)

        XCTAssertTrue(try JSONDecoder().decode(ProxyStatus.self, from: legacy).runtimeStateIsKnown)
        XCTAssertFalse(try JSONDecoder().decode(ProxyStatus.self, from: unknown).runtimeStateIsKnown)
    }

    func testValidatesAndNormalizesServerURL() throws {
        XCTAssertEqual(
            try APIClient.validatedBaseURL("  http://192.168.1.20:17890/  ").absoluteString,
            "http://192.168.1.20:17890/"
        )
        XCTAssertThrowsError(try APIClient.validatedBaseURL("192.168.1.20:17890"))
        XCTAssertThrowsError(try APIClient.validatedBaseURL("ftp://192.168.1.20"))
        XCTAssertThrowsError(try APIClient.validatedBaseURL("https://user@example.com"))
        XCTAssertThrowsError(try APIClient.validatedBaseURL("https://example.com?token=secret"))
        XCTAssertThrowsError(try APIClient.validatedBaseURL("https://example.com#fragment"))
    }

    func testServerURLValidationUsesChineseFeedback() {
        XCTAssertThrowsError(try APIClient.validatedBaseURL("192.168.1.20:17890")) { error in
            XCTAssertEqual(error.localizedDescription, "请输入完整的服务器地址，例如 http://192.168.1.20:17890。")
        }
    }

    func testTailscaleConnectionErrorsExplainHowToReconnect() {
        let expected = "无法通过 Tailscale 连接这台 Mac。请打开 iPhone 上的 Tailscale，确认状态为“已连接”并与 Mac 登录同一个 Tailnet，然后返回重试。"
        let connectionErrors: [URLError.Code] = [
            .timedOut,
            .cannotFindHost,
            .cannotConnectToHost,
            .dnsLookupFailed,
            .networkConnectionLost,
        ]

        for code in connectionErrors {
            XCTAssertEqual(
                APIClient.message(
                    for: URLError(code),
                    host: "macbook.example.ts.net."
                ),
                expected
            )
        }
    }

    func testLocalConnectionErrorKeepsLocalNetworkGuidance() {
        XCTAssertEqual(
            APIClient.message(
                for: URLError(.cannotConnectToHost),
                host: "192.168.1.20"
            ),
            "无法连接 192.168.1.20。请检查服务器地址、Mac 防火墙以及 Agent 是否仍在运行。"
        )
    }

    func testDynamicAPIPathPercentEncodesIdentifiers() {
        XCTAssertEqual(
            APIClient.path("api", "v1", "apps", "Claude Desktop", "providers", "a/b?#"),
            "/api/v1/apps/Claude%20Desktop/providers/a%2Fb%3F%23"
        )
    }

    func testNoContentDeleteAcceptsEmpty204Response() async throws {
        let client = makeClient { request in
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertEqual(request.url?.path, "/api/v1/devices/old-device")
            return Self.response(for: request, statusCode: 204, json: "")
        }

        try await client.requestNoContent("/api/v1/devices/old-device")
    }

    func testDeviceEndpointCanExplainOldAgent404() async {
        let expected = "Mac Agent 版本较旧，尚不支持这项设备授权操作。请先更新 Mac Agent。"
        let client = makeClient { request in
            Self.response(
                for: request,
                statusCode: 404,
                json: #"{"error":{"code":"not_found","message":"Not found","detail":null,"retryable":false}}"#
            )
        }

        do {
            try await client.requestNoContent(
                "/api/v1/devices/current",
                notFoundMessage: expected
            )
            XCTFail("旧 Agent 的 404 不应被视为成功。")
        } catch {
            XCTAssertEqual(error.localizedDescription, expected)
        }
    }

    func testUsageItemIdentifierIsStableWithoutPlanName() throws {
        let data = Data(#"{"planName":null,"total":100,"used":25,"remaining":75,"unit":"USD","extra":null}"#.utf8)
        let item = try JSONDecoder().decode(UsageItem.self, from: data)

        XCTAssertEqual(item.id, item.id)
        XCTAssertEqual(item.id, "usage|100.0|25.0|75.0|USD|")
    }

    func testDecodesAgentMutationResponses() throws {
        let switchData = Data(#"{"success":true,"previousProvider":"old","currentProvider":"new","timestamp":"2026-08-11T00:00:00Z"}"#.utf8)
        let switchResponse = try JSONDecoder().decode(SwitchResponse.self, from: switchData)
        XCTAssertTrue(switchResponse.success)
        XCTAssertEqual(switchResponse.currentProvider, "new")

        let usageData = Data(#"{"results":[{"app":"codex","providerId":"new","usage":{"state":"available","items":[],"lastRefresh":"2026-08-11T00:00:00Z","error":null}}]}"#.utf8)
        let usageResponse = try JSONDecoder().decode(RefreshAllResponse.self, from: usageData)
        XCTAssertEqual(usageResponse.results.first?.providerId, "new")
    }

    func testLocalizedAgentErrors() {
        XCTAssertEqual(
            APIClient.message(
                for: 409,
                error: ErrorBody(
                    code: "queue_required",
                    message: "Disable failover before clearing its queue"
                )
            ),
            "自动故障转移开启时不能清空队列，请先关闭自动故障转移。"
        )
        XCTAssertEqual(
            APIClient.message(
                for: 401,
                error: ErrorBody(code: "unauthorized", message: "Pairing code expired")
            ),
            "配对码已过期，请在 Mac Agent 中获取新的配对码。"
        )
        XCTAssertEqual(
            APIClient.message(
                for: 401,
                error: ErrorBody(code: "unauthorized", message: "Invalid pairing code")
            ),
            "这组配对码与当前 Mac Agent 不一致，可能已被其他设备使用，或 Agent 已重启。请在 Mac 重新生成配对码，并只使用本次输出的二维码。"
        )
        XCTAssertEqual(
            APIClient.message(
                for: 409,
                error: ErrorBody(
                    code: "proxy_managed_by_cc_switch_desktop",
                    message: "The proxy is running in the CC Switch desktop process"
                )
            ),
            "本地代理由 Mac 上的 CC Switch 主应用管理。请在 Mac 的 CC Switch 中关闭代理。"
        )
        XCTAssertEqual(
            APIClient.message(
                for: 409,
                error: ErrorBody(
                    code: "cannot_revoke_current_device",
                    message: "Pair another device before revoking the current one"
                )
            ),
            "不能从设备列表撤销当前 iPhone。请使用设置页底部的“撤销此设备并移除 Mac”。"
        )
    }

    func testUpdateTimestampTreatsSmallClockSkewAsJustNow() throws {
        let referenceDate = try XCTUnwrap(
            ISO8601DateFormatter().date(from: "2026-08-11T10:00:00Z")
        )

        XCTAssertEqual(
            formattedUpdateText(
                referenceDate.addingTimeInterval(-30),
                relativeTo: referenceDate
            ),
            "刚刚更新"
        )
        XCTAssertEqual(
            formattedUpdateText(
                referenceDate.addingTimeInterval(30),
                relativeTo: referenceDate
            ),
            "刚刚更新"
        )
        XCTAssertEqual(
            formattedUpdateText(
                referenceDate.addingTimeInterval(-30),
                relativeTo: referenceDate,
                isCached: true
            ),
            "上次更新：刚刚"
        )
    }

    func testRemoteUpdateTimestampPreservesUnparseableServerValue() {
        XCTAssertEqual(
            formattedRemoteUpdateText("unknown timestamp"),
            "更新于 unknown timestamp"
        )
    }

    @MainActor
    func testSwitchProviderAppliesConfirmedState() async throws {
        let client = makeClient { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(
                request.url?.absoluteString,
                "https://remote.example.com/api/v1/apps/codex/providers/new%2Fvalue/switch"
            )
            return Self.response(
                for: request,
                statusCode: 200,
                json: #"{"success":true,"previousProvider":"old","currentProvider":"new/value","timestamp":"2026-08-11T00:00:00Z"}"#
            )
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        let old = Self.provider(id: "old", active: true)
        let new = Self.provider(id: "new/value", active: false)
        store.providers = [old, new]

        await store.switchProvider(new)

        XCTAssertEqual(store.providers.first(where: { $0.active })?.id, "new/value")
        XCTAssertFalse(store.isPending("switch:new/value"))
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.confirmationMessage, "已切换到 new/value")
    }

    @MainActor
    func testQueueFailureRollsBackOptimisticRemoval() async throws {
        let client = makeClient { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            return Self.response(
                for: request,
                statusCode: 409,
                json: #"{"error":{"code":"queue_required","message":"Disable failover before clearing its queue","detail":null,"retryable":false}}"#
            )
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        store.providers = [Self.provider(id: "only", active: true)]
        store.failover = Self.failover(queue: [Self.queueItem(id: "only", priority: 1)])

        await store.removeQueue(at: IndexSet(integer: 0))

        XCTAssertEqual(store.failover?.queue.map(\.providerId), ["only"])
        XCTAssertFalse(store.isPending("queue"))
        XCTAssertEqual(
            store.errorMessage,
            "自动故障转移开启时不能清空队列，请先关闭自动故障转移。"
        )
    }

    @MainActor
    func testActionWithoutPairingShowsErrorInsteadOfSilentlyReturning() async {
        let store = RemoteStore(client: nil, loadPersistedState: false)

        await store.proxy(true)

        XCTAssertEqual(store.errorMessage, "尚未配对 Mac，请先完成配对。")
        XCTAssertFalse(store.isPending("proxy"))
    }

    @MainActor
    func testPairedDeviceRefreshMarksCurrentAndSynchronizesAuthorizationCount() async {
        let client = makeClient { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/api/v1/devices")
            return Self.response(
                for: request,
                statusCode: 200,
                json: #"[{"id":"old","name":"Simulator","pairedAt":"2026-08-10T00:00:00Z","lastSeen":null},{"id":"current","name":"iPhone","pairedAt":"2026-08-12T00:00:00Z","lastSeen":"2026-08-12T01:00:00Z","isCurrent":true}]"#
            )
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        defer { store.removeMacLocally() }
        store.status = Self.systemStatus(proxyRunning: true)

        let completed = await store.refreshPairedDevices()

        XCTAssertTrue(completed)
        XCTAssertTrue(store.pairedDevicesAreFresh)
        XCTAssertEqual(store.pairedDevices.map { $0.id }, ["current", "old"])
        XCTAssertEqual(store.currentDeviceID, "current")
        XCTAssertTrue(store.pairedDevices.first?.isCurrent == true)
        XCTAssertEqual(store.status?.connectedDevices, 2)
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testPairedDeviceRefreshFailureReportsNotCompleted() async {
        let client = makeClient { request in
            Self.response(
                for: request,
                statusCode: 503,
                json: #"{"error":{"code":"unavailable","message":"Unavailable","detail":null,"retryable":true}}"#
            )
        }
        let store = RemoteStore(client: client, loadPersistedState: false)

        let completed = await store.refreshPairedDevices()

        XCTAssertFalse(completed)
        XCTAssertFalse(store.pairedDevicesAreFresh)
        XCTAssertNotNil(store.errorMessage)
    }

    @MainActor
    func testSingleDeviceRevocationAccepts204AndUpdatesCount() async {
        let client = makeClient { request in
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertEqual(
                request.url?.absoluteString,
                "https://remote.example.com/api/v1/devices/old%2Fsimulator"
            )
            return Self.response(for: request, statusCode: 204, json: "")
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        let current = PairedDevice(
            id: "current",
            name: "当前 iPhone",
            pairedAt: "2026-08-12T00:00:00Z",
            lastSeen: nil,
            isCurrent: true
        )
        let old = PairedDevice(
            id: "old/simulator",
            name: "旧 Simulator",
            pairedAt: "2026-08-11T00:00:00Z",
            lastSeen: nil
        )
        store.pairedDevices = [current, old]
        store.pairedDevicesAreFresh = true
        store.status = Self.systemStatus(proxyRunning: true)
            .replacingConnectedDevices(with: 2)

        let revoked = await store.revokePairedDevice(old)

        XCTAssertTrue(revoked)
        XCTAssertEqual(store.pairedDevices, [current])
        XCTAssertEqual(store.status?.connectedDevices, 1)
        XCTAssertEqual(store.confirmationMessage, "已撤销 旧 Simulator 的访问授权")
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testSingleDeviceRevocationRequiresAnIdentifiedCurrentDevice() async {
        let client = makeClient { request in
            XCTFail("当前设备未识别时不应发送撤销请求：\(request.url?.path ?? "")")
            return Self.response(for: request, statusCode: 500, json: "{}")
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        let unmarked = PairedDevice(
            id: "legacy-device",
            name: "旧 Agent 设备",
            pairedAt: "2026-08-11T00:00:00Z",
            lastSeen: nil
        )
        store.pairedDevices = [unmarked]
        store.pairedDevicesAreFresh = true

        let revoked = await store.revokePairedDevice(unmarked)

        XCTAssertFalse(revoked)
        XCTAssertEqual(store.pairedDevices, [unmarked])
        XCTAssertEqual(
            store.errorMessage,
            "无法安全识别当前 iPhone，请先更新 Mac Agent 并刷新设备列表。"
        )
    }

    @MainActor
    func testSingleDeviceRevocationFailureKeepsAuthorizationListAndCount() async {
        let client = makeClient { request in
            XCTAssertEqual(request.httpMethod, "DELETE")
            return Self.response(
                for: request,
                statusCode: 503,
                json: #"{"error":{"code":"unavailable","message":"Unavailable","detail":null,"retryable":true}}"#
            )
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        let current = PairedDevice(
            id: "current",
            name: "当前 iPhone",
            pairedAt: "2026-08-12T00:00:00Z",
            lastSeen: nil,
            isCurrent: true
        )
        let old = PairedDevice(
            id: "old",
            name: "旧 Simulator",
            pairedAt: "2026-08-11T00:00:00Z",
            lastSeen: nil
        )
        store.pairedDevices = [current, old]
        store.pairedDevicesAreFresh = true
        store.status = Self.systemStatus(proxyRunning: true)
            .replacingConnectedDevices(with: 2)

        let revoked = await store.revokePairedDevice(old)

        XCTAssertFalse(revoked)
        XCTAssertEqual(store.pairedDevices, [current, old])
        XCTAssertEqual(store.status?.connectedDevices, 2)
        XCTAssertNotNil(store.errorMessage)
    }

    @MainActor
    func testBulkRevocationUsesAtomicEndpointAndRefreshesDevices() async {
        var requestedPaths: [String] = []
        let client = makeClient { request in
            requestedPaths.append(request.url?.path ?? "")
            switch (request.httpMethod, request.url?.path) {
            case ("DELETE", "/api/v1/devices/others"):
                return Self.response(for: request, statusCode: 200, json: #"{"revokedCount":2}"#)
            case ("GET", "/api/v1/devices"):
                return Self.response(
                    for: request,
                    statusCode: 200,
                    json: #"[{"id":"current","name":"iPhone","pairedAt":"2026-08-12T00:00:00Z","lastSeen":"2026-08-12T01:00:00Z","isCurrent":true}]"#
                )
            default:
                XCTFail("Unexpected request: \(request.httpMethod ?? "") \(request.url?.path ?? "")")
                return Self.response(for: request, statusCode: 404, json: "{}")
            }
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        defer { store.removeMacLocally() }
        store.pairedDevices = [
            PairedDevice(id: "current", name: "iPhone", pairedAt: "2026-08-12T00:00:00Z", lastSeen: nil, isCurrent: true),
            PairedDevice(id: "old-1", name: "Simulator", pairedAt: "2026-08-11T00:00:00Z", lastSeen: nil),
            PairedDevice(id: "old-2", name: "iPhone", pairedAt: "2026-08-10T00:00:00Z", lastSeen: nil),
        ]
        store.pairedDevicesAreFresh = true
        store.status = Self.systemStatus(proxyRunning: true)
            .replacingConnectedDevices(with: 100)

        let revoked = await store.revokeOtherPairedDevices()

        XCTAssertTrue(revoked)
        XCTAssertEqual(requestedPaths, ["/api/v1/devices/others", "/api/v1/devices"])
        XCTAssertEqual(store.pairedDevices.map { $0.id }, ["current"])
        XCTAssertEqual(store.status?.connectedDevices, 1)
        XCTAssertEqual(store.confirmationMessage, "已撤销 2 条旧设备授权")
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testBulkRevocationStaysAppliedWhenFollowUpRefreshFails() async {
        let client = makeClient { request in
            switch (request.httpMethod, request.url?.path) {
            case ("DELETE", "/api/v1/devices/others"):
                return Self.response(for: request, statusCode: 200, json: #"{"revokedCount":2}"#)
            case ("GET", "/api/v1/devices"):
                throw URLError(.timedOut)
            default:
                return Self.response(for: request, statusCode: 404, json: "{}")
            }
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        let current = PairedDevice(
            id: "current",
            name: "iPhone",
            pairedAt: "2026-08-12T00:00:00Z",
            lastSeen: nil,
            isCurrent: true
        )
        store.pairedDevices = [
            current,
            PairedDevice(id: "old-1", name: "Simulator", pairedAt: "2026-08-11T00:00:00Z", lastSeen: nil),
            PairedDevice(id: "old-2", name: "旧 iPhone", pairedAt: "2026-08-10T00:00:00Z", lastSeen: nil),
        ]
        store.pairedDevicesAreFresh = true
        store.status = Self.systemStatus(proxyRunning: true)
            .replacingConnectedDevices(with: 100)

        let revoked = await store.revokeOtherPairedDevices()

        XCTAssertTrue(revoked)
        XCTAssertEqual(store.pairedDevices, [current])
        XCTAssertEqual(store.status?.connectedDevices, 1)
        XCTAssertFalse(store.pairedDevicesAreFresh)
        XCTAssertEqual(store.errorMessage, "已撤销 2 条旧设备授权，但列表刷新失败，请稍后下拉刷新。")
    }

    @MainActor
    func testBulkRevocationKeepsKnownResultWhenFollowUpRefreshIsCancelled() async {
        let client = makeClient { request in
            switch (request.httpMethod, request.url?.path) {
            case ("DELETE", "/api/v1/devices/others"):
                return Self.response(for: request, statusCode: 200, json: #"{"revokedCount":2}"#)
            case ("GET", "/api/v1/devices"):
                throw URLError(.cancelled)
            default:
                return Self.response(for: request, statusCode: 404, json: "{}")
            }
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        let current = PairedDevice(
            id: "current",
            name: "iPhone",
            pairedAt: "2026-08-12T00:00:00Z",
            lastSeen: nil,
            isCurrent: true
        )
        store.pairedDevices = [
            current,
            PairedDevice(id: "old-1", name: "Simulator", pairedAt: "2026-08-11T00:00:00Z", lastSeen: nil),
            PairedDevice(id: "old-2", name: "旧 iPhone", pairedAt: "2026-08-10T00:00:00Z", lastSeen: nil),
        ]
        store.pairedDevicesAreFresh = true
        store.status = Self.systemStatus(proxyRunning: true)
            .replacingConnectedDevices(with: 3)

        let revoked = await store.revokeOtherPairedDevices()

        XCTAssertTrue(revoked)
        XCTAssertEqual(store.pairedDevices, [current])
        XCTAssertEqual(store.status?.connectedDevices, 1)
        XCTAssertTrue(store.pairedDevicesAreFresh)
        XCTAssertEqual(store.confirmationMessage, "已撤销 2 条旧设备授权")
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testRemoteCurrentRevocationFailureKeepsLocalConnectionAndCredential() async throws {
        let credentialKey = "ccswitch.remote.token"
        let previousCredential = Keychain.load(credentialKey)
        try Keychain.save("credential-that-must-survive", key: credentialKey)
        defer {
            if let previousCredential {
                try? Keychain.save(previousCredential, key: credentialKey)
            } else {
                Keychain.delete(credentialKey)
            }
        }
        let client = makeClient { request in
            XCTAssertEqual(request.url?.path, "/api/v1/devices/current")
            return Self.response(
                for: request,
                statusCode: 404,
                json: #"{"error":{"code":"not_found","message":"Not found","detail":null,"retryable":false}}"#
            )
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        store.isConnected = true
        let originalBaseURL = store.baseURL

        let revoked = await store.revokeCurrentDeviceAndRemoveMac()

        XCTAssertFalse(revoked)
        XCTAssertEqual(store.baseURL, originalBaseURL)
        XCTAssertTrue(store.isConnected)
        XCTAssertEqual(Keychain.load(credentialKey), "credential-that-must-survive")
        XCTAssertEqual(
            store.errorMessage,
            "Mac Agent 版本较旧，尚不支持这项设备授权操作。请先更新 Mac Agent。"
        )
    }

    @MainActor
    func testRemoteCurrentRevocation403KeepsCredentialAndConnection() async throws {
        let credentialKey = "ccswitch.remote.token"
        let previousCredential = Keychain.load(credentialKey)
        try Keychain.save("credential-that-must-survive-403", key: credentialKey)
        defer {
            if let previousCredential {
                try? Keychain.save(previousCredential, key: credentialKey)
            } else {
                Keychain.delete(credentialKey)
            }
        }
        let client = makeClient { request in
            XCTAssertEqual(request.url?.path, "/api/v1/devices/current")
            return Self.response(
                for: request,
                statusCode: 403,
                json: #"{"error":{"code":"forbidden","message":"Private network only","detail":null,"retryable":false}}"#
            )
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        store.isConnected = true
        let originalBaseURL = store.baseURL

        let removed = await store.revokeCurrentDeviceAndRemoveMac()

        XCTAssertFalse(removed)
        XCTAssertEqual(store.baseURL, originalBaseURL)
        XCTAssertTrue(store.isConnected)
        XCTAssertEqual(Keychain.load(credentialKey), "credential-that-must-survive-403")
        XCTAssertEqual(store.errorMessage, "Mac Agent 拒绝了当前网络的访问，请检查远程访问设置。")
    }

    @MainActor
    func testUnverified401DoesNotClaimRemoteAuthorizationWasRevoked() async throws {
        let credentialKey = "ccswitch.remote.token"
        let previousCredential = Keychain.load(credentialKey)
        try Keychain.save("credential-that-must-survive-proxy-401", key: credentialKey)
        defer {
            if let previousCredential {
                try? Keychain.save(previousCredential, key: credentialKey)
            } else {
                Keychain.delete(credentialKey)
            }
        }
        let client = makeClient { request in
            XCTAssertEqual(request.url?.path, "/api/v1/devices/current")
            return Self.response(for: request, statusCode: 401, json: "Proxy login required")
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        store.isConnected = true
        let originalBaseURL = store.baseURL

        let removed = await store.revokeCurrentDeviceAndRemoveMac()

        XCTAssertFalse(removed)
        XCTAssertEqual(store.baseURL, originalBaseURL)
        XCTAssertEqual(Keychain.load(credentialKey), "credential-that-must-survive-proxy-401")
        XCTAssertNil(store.confirmationMessage)
        XCTAssertEqual(store.errorMessage, "配对凭据已失效或被撤销，请重新配对这台 Mac。")
    }

    @MainActor
    func testMissingLocalCredentialDoesNotClaimRemoteAuthorizationWasRevoked() async throws {
        let credentialKey = "ccswitch.remote.token"
        let previousCredential = Keychain.load(credentialKey)
        Keychain.delete(credentialKey)
        defer {
            if let previousCredential {
                try? Keychain.save(previousCredential, key: credentialKey)
            }
        }
        let store = RemoteStore(client: nil, loadPersistedState: false)
        store.baseURL = "https://remote.example.com"
        store.isConnected = true

        let removed = await store.revokeCurrentDeviceAndRemoveMac()

        XCTAssertFalse(removed)
        XCTAssertEqual(store.baseURL, "https://remote.example.com")
        XCTAssertNil(store.confirmationMessage)
        XCTAssertEqual(store.errorMessage, "配对凭据不存在，请重新配对这台 Mac。")
    }

    @MainActor
    func testRemoteCurrentRevocationClearsLocalConnectionAndCredentialOnlyAfter204() async throws {
        let credentialKey = "ccswitch.remote.token"
        let previousCredential = Keychain.load(credentialKey)
        try Keychain.save("credential-to-revoke", key: credentialKey)
        defer {
            if let previousCredential {
                try? Keychain.save(previousCredential, key: credentialKey)
            } else {
                Keychain.delete(credentialKey)
            }
        }
        let client = makeClient { request in
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertEqual(request.url?.path, "/api/v1/devices/current")
            return Self.response(for: request, statusCode: 204, json: "")
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        store.isConnected = true

        let revoked = await store.revokeCurrentDeviceAndRemoveMac()

        XCTAssertTrue(revoked)
        XCTAssertTrue(store.baseURL.isEmpty)
        XCTAssertFalse(store.isConnected)
        XCTAssertNil(store.currentDeviceID)
        XCTAssertNil(Keychain.load(credentialKey))
        XCTAssertEqual(store.confirmationMessage, "此 iPhone 的远端授权已撤销，Mac 已移除")
    }

    @MainActor
    func testRemoteCurrentRevocationClearsInvalidCredentialAfter401() async throws {
        let credentialKey = "ccswitch.remote.token"
        let previousCredential = Keychain.load(credentialKey)
        try Keychain.save("already-revoked-credential", key: credentialKey)
        defer {
            if let previousCredential {
                try? Keychain.save(previousCredential, key: credentialKey)
            } else {
                Keychain.delete(credentialKey)
            }
        }
        let client = makeClient { request in
            XCTAssertEqual(request.url?.path, "/api/v1/devices/current")
            return Self.response(
                for: request,
                statusCode: 401,
                json: #"{"error":{"code":"unauthorized","message":"Invalid or revoked token","detail":null,"retryable":false}}"#
            )
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        store.isConnected = true

        let removed = await store.revokeCurrentDeviceAndRemoveMac()

        XCTAssertTrue(removed)
        XCTAssertTrue(store.baseURL.isEmpty)
        XCTAssertFalse(store.isConnected)
        XCTAssertNil(Keychain.load(credentialKey))
        XCTAssertEqual(store.confirmationMessage, "此 iPhone 的远端授权已失效，Mac 已移除")
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testPairingRejectsNonASCIIDigitsBeforeNetworking() async {
        let store = RemoteStore(client: nil, loadPersistedState: false)

        let paired = await store.pair(
            server: "http://192.168.1.5:17890",
            code: "１２３４５６７８",
            deviceName: "iPhone"
        )

        XCTAssertFalse(paired)
        XCTAssertEqual(store.errorMessage, "请输入 Mac Agent 显示的 8 位配对码。")
        XCTAssertFalse(store.isPending("pair"))
    }

    @MainActor
    func testFailedRepairDoesNotReportSuccessFromPreviousConnection() async {
        let store = RemoteStore(client: nil, loadPersistedState: false)
        store.isConnected = true

        let paired = await store.pair(
            server: "http://192.168.1.5:17890",
            code: "１２３４５６７８",
            deviceName: "iPhone"
        )

        XCTAssertFalse(paired)
        XCTAssertTrue(store.isConnected)
    }

    @MainActor
    func testPartialRefreshMarksCachedSystemStatusAsStale() async {
        let client = makeClient { request in
            if request.url?.path == "/api/v1/apps" {
                return Self.response(for: request, statusCode: 200, json: "[]")
            }
            return Self.response(
                for: request,
                statusCode: 503,
                json: #"{"error":{"code":"unavailable","message":"Status unavailable","detail":null,"retryable":true}}"#
            )
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        store.status = Self.systemStatus(proxyRunning: true)
        store.statusIsFresh = true

        await store.refresh()

        XCTAssertTrue(store.isConnected)
        XCTAssertFalse(store.statusIsFresh)
        XCTAssertEqual(store.status?.proxy.running, true)
    }

    @MainActor
    func testHomeAppRefreshKeepsSelectionAndUpdatesOnlyRequestedApp() async {
        let client = makeClient { request in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/api/v1/apps/claude/providers"):
                return Self.response(
                    for: request,
                    statusCode: 200,
                    json: #"[{"id":"claude-main","name":"Claude Main","providerType":"custom","enabled":true,"active":true,"notes":null,"usage":{"state":"never","items":[],"lastRefresh":null,"error":null},"health":{"status":"unknown","latencyMs":null,"httpStatus":null,"error":null,"lastCheck":null,"retryCount":null,"model":null,"endpoint":null}}]"#
                )
            case ("POST", "/api/v1/apps/claude/providers/claude-main/usage/refresh"):
                return Self.response(
                    for: request,
                    statusCode: 200,
                    json: #"{"state":"available","items":[{"planName":"月度额度","total":100,"used":20,"remaining":80,"unit":"USD","extra":null}],"lastRefresh":"2026-08-11T09:00:00Z","error":null}"#
                )
            default:
                XCTFail("Unexpected request: \(request.httpMethod ?? "") \(request.url?.path ?? "")")
                return Self.response(for: request, statusCode: 404, json: "{}")
            }
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        let codexProvider = Self.provider(id: "codex-main", active: true)
        let claude = Self.app(id: "claude", name: "Claude Code")
        store.selectedApp = "codex"
        store.providers = [codexProvider]
        store.providerSnapshotsByApp = ["codex": [codexProvider]]

        await store.refreshHomeApp(claude)

        XCTAssertEqual(store.selectedApp, "codex")
        XCTAssertEqual(store.providers.map(\.id), ["codex-main"])
        XCTAssertEqual(store.providerSnapshotsByApp["codex"]?.map(\.id), ["codex-main"])
        XCTAssertEqual(
            store.providerSnapshotsByApp["claude"]?.first?.usage.items.first?.remaining,
            80
        )
        XCTAssertTrue(store.providerSnapshotsAreFresh["claude"] == true)
        XCTAssertFalse(store.isPending("home:claude"))
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testRefreshAllUsageKeepsPerAppSnapshotsIsolated() async {
        let client = makeClient { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/api/v1/providers/usage/refresh-all")
            return Self.response(
                for: request,
                statusCode: 200,
                json: #"{"results":[{"app":"codex","providerId":"shared","usage":{"state":"available","items":[{"planName":"Codex","total":100,"used":25,"remaining":75,"unit":"USD","extra":null}],"lastRefresh":"2026-08-11T09:00:00Z","error":null}},{"app":"claude","providerId":"shared","usage":{"state":"available","items":[{"planName":"Claude","total":200,"used":50,"remaining":150,"unit":"USD","extra":null}],"lastRefresh":"2026-08-11T09:00:00Z","error":null}}]}"#
            )
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        let sharedProvider = Self.provider(id: "shared", active: true)
        store.selectedApp = "codex"
        store.providers = [sharedProvider]
        store.providerSnapshotsByApp = [
            "codex": [sharedProvider],
            "claude": [sharedProvider]
        ]

        await store.refreshAllUsage()

        XCTAssertEqual(store.selectedApp, "codex")
        XCTAssertEqual(store.providers.first?.usage.items.first?.remaining, 75)
        XCTAssertEqual(
            store.providerSnapshotsByApp["codex"]?.first?.usage.items.first?.remaining,
            75
        )
        XCTAssertEqual(
            store.providerSnapshotsByApp["claude"]?.first?.usage.items.first?.remaining,
            150
        )
    }

    private func makeClient(
        handler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)
    ) -> APIClient {
        MockURLProtocol.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return APIClient(
            baseURL: URL(string: "https://remote.example.com")!,
            token: "token",
            session: URLSession(configuration: configuration)
        )
    }

    private static func response(
        for request: URLRequest,
        statusCode: Int,
        json: String
    ) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (response, Data(json.utf8))
    }

    private static func provider(id: String, active: Bool) -> Provider {
        Provider(
            id: id,
            name: id,
            providerType: "custom",
            enabled: true,
            active: active,
            notes: nil,
            usage: UsageSnapshot(state: "never", items: [], lastRefresh: nil, error: nil),
            health: HealthSnapshot(
                status: "unknown",
                latencyMs: nil,
                httpStatus: nil,
                error: nil,
                lastCheck: nil,
                retryCount: nil,
                model: nil,
                endpoint: nil
            )
        )
    }

    private static func app(id: String, name: String) -> RemoteApp {
        RemoteApp(
            id: id,
            name: name,
            supportsSwitching: true,
            supportsProxy: true,
            supportsFailover: true
        )
    }

    private static func queueItem(id: String, priority: Int) -> FailoverQueueItem {
        FailoverQueueItem(
            providerId: id,
            providerName: id,
            priority: priority,
            health: provider(id: id, active: false).health
        )
    }

    private static func systemStatus(proxyRunning: Bool) -> SystemStatus {
        SystemStatus(
            ccSwitchVersion: "3.19.2",
            agentVersion: "0.3.0",
            hostName: "Mac",
            uptimeSeconds: 1,
            proxy: ProxyStatus(
                running: proxyRunning,
                runtimeState: proxyRunning ? "running" : "stopped",
                address: "127.0.0.1",
                port: 15721,
                activeConnections: 0,
                totalRequests: 0,
                successRequests: 0,
                failedRequests: 0,
                uptimeSeconds: 1,
                currentProvider: nil,
                lastError: nil,
                failoverCount: 0
            ),
            takeoverActive: false,
            connectedDevices: 1,
            connectedApps: []
        )
    }

    private static func failover(queue: [FailoverQueueItem]) -> FailoverStatus {
        FailoverStatus(
            enabled: true,
            proxyEnabled: true,
            takeoverEnabled: true,
            queue: queue,
            currentProvider: queue.first?.providerId,
            activeFailoverState: "armed",
            prerequisiteStatus: Prerequisites(
                proxyRunning: true,
                takeoverEnabled: true,
                queueConfigured: !queue.isEmpty,
                ready: !queue.isEmpty,
                reasons: []
            ),
            circuitBreaker: CircuitBreakerInfo(
                failureThreshold: 3,
                successThreshold: 2,
                timeoutSeconds: 60,
                errorRateThreshold: 0.5,
                minimumRequests: 5
            )
        )
    }
}

private final class MockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
