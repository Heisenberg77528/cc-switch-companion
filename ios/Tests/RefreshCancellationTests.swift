import XCTest
@testable import CCSwitchRemote

final class RefreshCancellationTests: XCTestCase {
    override func tearDown() {
        RefreshCancellationURLProtocol.handler = nil
        super.tearDown()
    }

    func testAPIClientPreservesURLCancellation() async {
        let client = makeClient { _ in
            throw URLError(.cancelled)
        }

        do {
            let _: [RemoteApp] = try await client.request("/api/v1/apps")
            XCTFail("A cancelled URL load must not produce a response.")
        } catch is CancellationError {
            // Expected: cancellation is control flow, not a user-facing network failure.
        } catch {
            XCTFail("Expected CancellationError, received \(error).")
        }
    }

    @MainActor
    func testCancelledRefreshIsSilentAndKeepsConnectionState() async {
        let recorder = RefreshRequestRecorder()
        let client = makeClient { request in
            recorder.record(request.url?.path ?? "")
            throw URLError(.cancelled)
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        let previousUpdate = Date(timeIntervalSince1970: 1_700_000_000)
        store.isConnected = true
        store.statusIsFresh = true
        store.lastUpdatedAt = previousUpdate

        let completed = await store.refresh()

        XCTAssertFalse(completed)
        XCTAssertNil(store.errorMessage)
        XCTAssertTrue(store.isConnected)
        XCTAssertTrue(store.statusIsFresh)
        XCTAssertEqual(store.lastUpdatedAt, previousUpdate)
        XCTAssertFalse(store.pendingOperations.contains { $0.hasPrefix("refresh:") })
        XCTAssertFalse(store.isLoading)
        XCTAssertFalse(recorder.paths.isEmpty)
        XCTAssertTrue(
            recorder.paths.allSatisfy { $0 == "/api/v1/status" || $0 == "/api/v1/apps" },
            "Cancellation must stop before any per-app fan-out starts."
        )
    }

    @MainActor
    func testCancelledAppRefreshReportsNotCompleted() async {
        let client = makeClient { _ in
            throw URLError(.cancelled)
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        store.isConnected = true

        let completed = await store.refreshApp()

        XCTAssertFalse(completed)
        XCTAssertNil(store.errorMessage)
        XCTAssertTrue(store.isConnected)
        XCTAssertFalse(store.isLoading)
    }

    @MainActor
    func testLateGlobalStatusCannotRestoreARevokedAuthorizationCount() async {
        let statusGate = RefreshResponseGate()
        let statusStarted = expectation(description: "Global status request started")
        let client = makeClient { request in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/api/v1/status"):
                statusStarted.fulfill()
                statusGate.wait()
                return Self.response(for: request, json: Self.staleDeviceCountStatusJSON)
            case ("GET", "/api/v1/apps"):
                return Self.response(for: request, json: "[]")
            case ("GET", "/api/v1/apps/codex/providers"):
                return Self.response(for: request, json: "[]")
            case ("GET", "/api/v1/apps/codex/failover"):
                return Self.response(for: request, json: Self.failoverJSON)
            case ("GET", "/api/v1/apps/codex/failover/events"):
                return Self.response(for: request, json: "[]")
            case ("DELETE", "/api/v1/devices/old"):
                return Self.response(for: request, statusCode: 204, json: "")
            default:
                return Self.response(for: request, statusCode: 404, json: "{}")
            }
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
        store.status = try! JSONDecoder().decode(
            SystemStatus.self,
            from: Data(Self.staleDeviceCountStatusJSON.utf8)
        )
        store.statusIsFresh = true
        store.pairedDevices = [current, old]
        store.pairedDevicesAreFresh = true

        let refresh = Task { await store.refresh() }
        await fulfillment(of: [statusStarted], timeout: 1)

        let revoked = await store.revokePairedDevice(old)
        XCTAssertTrue(revoked)
        XCTAssertEqual(store.status?.connectedDevices, 1)

        statusGate.open(permits: 1)
        _ = await refresh.value

        XCTAssertEqual(store.status?.connectedDevices, 1)
        XCTAssertEqual(store.pairedDevices, [current])
    }

    @MainActor
    func testKnownBatchMutationCountWinsWhenStatusWasInitiallyMissing() async {
        let statusGate = RefreshResponseGate()
        let statusStarted = expectation(description: "Global status request started")
        let client = makeClient { request in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/api/v1/status"):
                statusStarted.fulfill()
                statusGate.wait()
                return Self.response(for: request, json: Self.staleDeviceCountStatusJSON)
            case ("GET", "/api/v1/apps"):
                return Self.response(for: request, json: "[]")
            case ("GET", "/api/v1/apps/codex/providers"):
                return Self.response(for: request, json: "[]")
            case ("GET", "/api/v1/apps/codex/failover"):
                return Self.response(for: request, json: Self.failoverJSON)
            case ("GET", "/api/v1/apps/codex/failover/events"):
                return Self.response(for: request, json: "[]")
            case ("DELETE", "/api/v1/devices/others"):
                return Self.response(for: request, json: #"{"revokedCount":1}"#)
            case ("GET", "/api/v1/devices"):
                throw URLError(.timedOut)
            default:
                return Self.response(for: request, statusCode: 404, json: "{}")
            }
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

        let refresh = Task { await store.refresh() }
        await fulfillment(of: [statusStarted], timeout: 1)

        let revoked = await store.revokeOtherPairedDevices()
        XCTAssertTrue(revoked)
        XCTAssertNil(store.status)
        XCTAssertEqual(store.pairedDevices, [current])
        XCTAssertFalse(store.pairedDevicesAreFresh)

        statusGate.open(permits: 1)
        _ = await refresh.value

        XCTAssertEqual(store.status?.connectedDevices, 1)
        XCTAssertEqual(store.pairedDevices, [current])
    }

    @MainActor
    func testDisconnectInvalidatesSlowAppRefreshAndRejectsLateWriteback() async {
        let responseGate = RefreshResponseGate()
        let requestsStarted = expectation(description: "Direct app refresh requests started")
        requestsStarted.expectedFulfillmentCount = 3
        let client = makeClient { request in
            let path = request.url?.path ?? ""
            if path.hasPrefix("/api/v1/apps/codex/") {
                requestsStarted.fulfill()
                responseGate.wait()
            }

            switch path {
            case "/api/v1/apps/codex/providers":
                return Self.response(for: request, json: Self.oldProviderJSON)
            case "/api/v1/apps/codex/failover":
                return Self.response(for: request, json: Self.failoverJSON)
            case "/api/v1/apps/codex/failover/events":
                return Self.response(for: request, json: Self.oldEventJSON)
            default:
                return Self.response(for: request, statusCode: 404, json: "{}")
            }
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        store.isConnected = true

        let refresh = Task { await store.refreshApp() }
        await fulfillment(of: [requestsStarted], timeout: 1)
        store.removeMacLocally()
        responseGate.open(permits: 3)
        let completed = await refresh.value

        XCTAssertFalse(completed)
        XCTAssertFalse(store.isConnected)
        XCTAssertTrue(store.providers.isEmpty)
        XCTAssertNil(store.failover)
        XCTAssertTrue(store.events.isEmpty)
        XCTAssertNil(store.lastUpdatedAt)
        XCTAssertFalse(store.isLoading)
    }

    @MainActor
    func testLocalRemovalRejectsLateProxyMutationResponse() async {
        let responseGate = RefreshResponseGate()
        let requestStarted = expectation(description: "Proxy mutation request started")
        let client = makeClient { request in
            guard request.url?.path == "/api/v1/proxy/start" else {
                return Self.response(for: request, statusCode: 404, json: "{}")
            }
            requestStarted.fulfill()
            responseGate.wait()
            return Self.response(for: request, json: Self.runningProxyJSON)
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        store.status = try! JSONDecoder().decode(
            SystemStatus.self,
            from: Data(Self.statusJSON.utf8)
        )
        store.isConnected = true

        let mutation = Task { await store.proxy(true) }
        await fulfillment(of: [requestStarted], timeout: 1)
        XCTAssertTrue(store.removeMacLocally())
        responseGate.open(permits: 1)
        await mutation.value

        XCTAssertNil(store.status)
        XCTAssertFalse(store.isConnected)
        XCTAssertNil(store.confirmationMessage)
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.isPending("proxy"))
    }

    @MainActor
    func testLocalRemovalRejectsLateFailoverMutationResponse() async {
        let responseGate = RefreshResponseGate()
        let requestStarted = expectation(description: "Failover mutation request started")
        let client = makeClient { request in
            guard request.url?.path == "/api/v1/apps/codex/failover/enable" else {
                return Self.response(for: request, statusCode: 404, json: "{}")
            }
            requestStarted.fulfill()
            responseGate.wait()
            return Self.response(for: request, json: Self.failoverJSON)
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        store.failover = try! JSONDecoder().decode(
            FailoverStatus.self,
            from: Data(Self.failoverJSON.utf8)
        )
        store.isConnected = true

        let mutation = Task { await store.setFailover(true) }
        await fulfillment(of: [requestStarted], timeout: 1)
        XCTAssertTrue(store.removeMacLocally())
        responseGate.open(permits: 1)
        await mutation.value

        XCTAssertNil(store.failover)
        XCTAssertNil(store.status)
        XCTAssertFalse(store.isConnected)
        XCTAssertNil(store.confirmationMessage)
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.isPending("failover"))
    }

    @MainActor
    func testLocalRemovalInvalidatesSlowPairedDeviceRefresh() async {
        let responseGate = RefreshResponseGate()
        let requestStarted = expectation(description: "Paired device request started")
        let client = makeClient { request in
            XCTAssertEqual(request.url?.path, "/api/v1/devices")
            requestStarted.fulfill()
            responseGate.wait()
            return Self.response(
                for: request,
                json: #"[{"id":"late-device","name":"Late iPhone","pairedAt":"2026-08-12T00:00:00Z","lastSeen":null,"isCurrent":true}]"#
            )
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        store.isConnected = true

        let refresh = Task { await store.refreshPairedDevices() }
        await fulfillment(of: [requestStarted], timeout: 1)
        store.removeMacLocally()
        responseGate.open(permits: 1)
        let completed = await refresh.value

        XCTAssertFalse(completed)
        XCTAssertTrue(store.pairedDevices.isEmpty)
        XCTAssertFalse(store.pairedDevicesAreFresh)
        XCTAssertNil(store.currentDeviceID)
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.isPending("devices"))
    }

    @MainActor
    func testLatePairedDeviceRefreshFailureCannotOverwriteSuccessfulRevocation() async {
        let responseGate = RefreshResponseGate()
        let requestStarted = expectation(description: "Paired device request started")
        let client = makeClient { request in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/api/v1/devices"):
                requestStarted.fulfill()
                responseGate.wait()
                throw URLError(.timedOut)
            case ("DELETE", "/api/v1/devices/old"):
                return Self.response(for: request, statusCode: 204, json: "")
            default:
                return Self.response(for: request, statusCode: 404, json: "{}")
            }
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

        let refresh = Task { await store.refreshPairedDevices() }
        await fulfillment(of: [requestStarted], timeout: 1)

        let revoked = await store.revokePairedDevice(old)
        XCTAssertTrue(revoked)
        XCTAssertEqual(store.pairedDevices, [current])
        XCTAssertEqual(store.confirmationMessage, "已撤销 旧 Simulator 的访问授权")

        responseGate.open(permits: 1)
        let refreshed = await refresh.value

        XCTAssertFalse(refreshed)
        XCTAssertTrue(store.pairedDevicesAreFresh)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.confirmationMessage, "已撤销 旧 Simulator 的访问授权")
        XCTAssertEqual(store.pairedDevices, [current])
    }

    @MainActor
    func testSuccessfulPairInvalidatesOldAppRefreshGeneration() async {
        let recorder = RefreshRequestRecorder()
        let oldResponseGate = RefreshResponseGate()
        let oldRequestsStarted = expectation(description: "Old credential app requests started")
        oldRequestsStarted.expectedFulfillmentCount = 3
        let replacementRequestsStarted = expectation(description: "Replacement credential app requests started")
        replacementRequestsStarted.expectedFulfillmentCount = 3
        let client = makeClient { request in
            let path = request.url?.path ?? ""
            let occurrence = recorder.record(path)

            if path.hasPrefix("/api/v1/apps/codex/") {
                if occurrence == 1 {
                    oldRequestsStarted.fulfill()
                    oldResponseGate.wait()
                } else if occurrence == 2 {
                    replacementRequestsStarted.fulfill()
                }
            }

            switch path {
            case "/api/v1/pair":
                return Self.response(for: request, json: Self.pairResponseJSON)
            case "/api/v1/status":
                return Self.response(for: request, json: Self.pairedStatusJSON)
            case "/api/v1/apps":
                return Self.response(for: request, json: "[]")
            case "/api/v1/apps/codex/providers":
                return Self.response(for: request, json: occurrence == 1 ? Self.oldProviderJSON : "[]")
            case "/api/v1/apps/codex/failover":
                return Self.response(for: request, json: Self.failoverJSON)
            case "/api/v1/apps/codex/failover/events":
                return Self.response(for: request, json: occurrence == 1 ? Self.oldEventJSON : "[]")
            default:
                return Self.response(for: request, statusCode: 404, json: "{}")
            }
        }
        let store = RemoteStore(
            client: client,
            pairingClient: client,
            loadPersistedState: false
        )
        defer { store.removeMacLocally() }

        let oldRefresh = Task { await store.refreshApp() }
        await fulfillment(of: [oldRequestsStarted], timeout: 1)
        let paired = await store.pair(
            server: "https://new.example.com",
            code: "12345678",
            deviceName: "Replacement iPhone",
            attemptID: "replacement-pair-attempt"
        )
        oldResponseGate.open(permits: 3)
        let oldCompleted = await oldRefresh.value
        await fulfillment(of: [replacementRequestsStarted], timeout: 1)
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertTrue(paired)
        XCTAssertFalse(oldCompleted)
        XCTAssertEqual(store.baseURL, "https://new.example.com")
        XCTAssertEqual(store.hostName, "Paired Mac")
        XCTAssertEqual(store.currentDeviceID, "replacement-device")
        XCTAssertTrue(store.isConnected)
        XCTAssertFalse(store.providers.contains { $0.id == "old-provider" })
        XCTAssertFalse(store.events.contains { $0.toProvider == "old-provider" })
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testCancellationStopsBeforeRemainingAppFanOut() async {
        let recorder = RefreshRequestRecorder()
        let client = makeClient { request in
            let path = request.url?.path ?? ""
            recorder.record(path)

            switch path {
            case "/api/v1/status":
                return Self.response(for: request, json: Self.statusJSON)
            case "/api/v1/apps":
                return Self.response(for: request, json: Self.twoAppsJSON)
            case "/api/v1/apps/codex/providers":
                throw URLError(.cancelled)
            case "/api/v1/apps/codex/failover":
                return Self.response(for: request, json: Self.failoverJSON)
            case "/api/v1/apps/codex/failover/events":
                return Self.response(for: request, json: "[]")
            default:
                return Self.response(for: request, statusCode: 404, json: "{}")
            }
        }
        let store = RemoteStore(client: client, loadPersistedState: false)

        let completed = await store.refresh()

        XCTAssertFalse(completed)
        XCTAssertNil(store.errorMessage)
        XCTAssertTrue(store.isConnected)
        XCTAssertTrue(store.statusIsFresh)
        XCTAssertFalse(
            recorder.paths.contains { $0.hasPrefix("/api/v1/apps/claude/") },
            "A cancelled selected-app refresh must stop the remaining overview fan-out."
        )
        XCTAssertFalse(store.pendingOperations.contains { $0.hasPrefix("refresh:") })
        XCTAssertFalse(store.isPending("app:codex"))
    }

    @MainActor
    func testConcurrentRefreshCallsShareOneInFlightTask() async {
        let recorder = RefreshRequestRecorder()
        let client = makeClient { request in
            let path = request.url?.path ?? ""
            recorder.record(path)
            Thread.sleep(forTimeInterval: 0.04)

            switch path {
            case "/api/v1/status":
                return Self.response(for: request, json: Self.statusJSON)
            case "/api/v1/apps":
                return Self.response(for: request, json: "[]")
            case "/api/v1/apps/codex/providers":
                return Self.response(for: request, json: "[]")
            case "/api/v1/apps/codex/failover":
                return Self.response(for: request, json: Self.failoverJSON)
            case "/api/v1/apps/codex/failover/events":
                return Self.response(for: request, json: "[]")
            default:
                return Self.response(for: request, statusCode: 404, json: "{}")
            }
        }
        let store = RemoteStore(client: client, loadPersistedState: false)

        async let first: Bool = store.refresh()
        async let second: Bool = store.refresh()
        let results = await (first, second)

        XCTAssertTrue(results.0)
        XCTAssertTrue(results.1)
        XCTAssertEqual(recorder.count(of: "/api/v1/status"), 1)
        XCTAssertEqual(recorder.count(of: "/api/v1/apps"), 1)
        XCTAssertEqual(recorder.count(of: "/api/v1/apps/codex/providers"), 1)
        XCTAssertEqual(recorder.count(of: "/api/v1/apps/codex/failover"), 1)
        XCTAssertEqual(recorder.count(of: "/api/v1/apps/codex/failover/events"), 1)
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.pendingOperations.contains { $0.hasPrefix("refresh:") })
    }

    @MainActor
    func testCancelledCallerDoesNotReportSuccessWhileSharedRefreshCompletes() async {
        let responseGate = RefreshResponseGate()
        let requestsStarted = expectation(description: "Shared refresh requests started")
        requestsStarted.expectedFulfillmentCount = 2
        let client = makeClient { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/status" || path == "/api/v1/apps" {
                requestsStarted.fulfill()
                responseGate.wait()
            }

            switch path {
            case "/api/v1/status":
                return Self.response(for: request, json: Self.statusJSON)
            case "/api/v1/apps":
                return Self.response(for: request, json: "[]")
            case "/api/v1/apps/codex/providers":
                return Self.response(for: request, json: "[]")
            case "/api/v1/apps/codex/failover":
                return Self.response(for: request, json: Self.failoverJSON)
            case "/api/v1/apps/codex/failover/events":
                return Self.response(for: request, json: "[]")
            default:
                return Self.response(for: request, statusCode: 404, json: "{}")
            }
        }
        let store = RemoteStore(client: client, loadPersistedState: false)

        let caller = Task { await store.refresh() }
        await fulfillment(of: [requestsStarted], timeout: 1)
        caller.cancel()
        responseGate.open(permits: 2)
        let completedForCaller = await caller.value

        XCTAssertFalse(completedForCaller)
        XCTAssertTrue(store.isConnected)
        XCTAssertEqual(store.status?.hostName, "Mac")
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.isLoading)
    }

    @MainActor
    func testDisconnectInvalidatesSlowRefreshAndRejectsLateWriteback() async {
        let recorder = RefreshRequestRecorder()
        let responseGate = RefreshResponseGate()
        let requestsStarted = expectation(description: "Initial refresh requests started")
        requestsStarted.expectedFulfillmentCount = 2
        let client = makeClient { request in
            let path = request.url?.path ?? ""
            recorder.record(path)
            if path == "/api/v1/status" || path == "/api/v1/apps" {
                requestsStarted.fulfill()
                responseGate.wait()
            }

            switch path {
            case "/api/v1/status":
                return Self.response(for: request, json: Self.statusJSON)
            case "/api/v1/apps":
                return Self.response(for: request, json: Self.twoAppsJSON)
            default:
                return Self.response(for: request, statusCode: 404, json: "{}")
            }
        }
        let store = RemoteStore(client: client, loadPersistedState: false)
        store.isConnected = true

        let refresh = Task { await store.refresh() }
        await fulfillment(of: [requestsStarted], timeout: 1)
        store.removeMacLocally()
        responseGate.open(permits: 2)
        let completed = await refresh.value

        XCTAssertFalse(completed)
        XCTAssertFalse(store.isConnected)
        XCTAssertNil(store.status)
        XCTAssertTrue(store.apps.isEmpty)
        XCTAssertNil(store.lastUpdatedAt)
        XCTAssertFalse(store.isLoading)
    }

    @MainActor
    func testReplacementRefreshDoesNotJoinOldTaskOrLoseItsHandle() async {
        let recorder = RefreshRequestRecorder()
        let oldResponseGate = RefreshResponseGate()
        let replacementResponseGate = RefreshResponseGate()
        let oldRequestsStarted = expectation(description: "Old refresh requests started")
        oldRequestsStarted.expectedFulfillmentCount = 2
        let replacementRequestsStarted = expectation(description: "Replacement refresh requests started")
        replacementRequestsStarted.expectedFulfillmentCount = 2
        let client = makeClient { request in
            let path = request.url?.path ?? ""
            let occurrence = recorder.record(path)

            if path == "/api/v1/status" || path == "/api/v1/apps" {
                if occurrence == 1 {
                    oldRequestsStarted.fulfill()
                    oldResponseGate.wait()
                } else if occurrence == 2 {
                    replacementRequestsStarted.fulfill()
                    replacementResponseGate.wait()
                }
            }

            switch path {
            case "/api/v1/status":
                let json = occurrence == 1 ? Self.statusJSON : Self.replacementStatusJSON
                return Self.response(for: request, json: json)
            case "/api/v1/apps":
                return Self.response(for: request, json: occurrence == 1 ? Self.twoAppsJSON : "[]")
            case "/api/v1/apps/codex/providers":
                return Self.response(for: request, json: "[]")
            case "/api/v1/apps/codex/failover":
                return Self.response(for: request, json: Self.failoverJSON)
            case "/api/v1/apps/codex/failover/events":
                return Self.response(for: request, json: "[]")
            default:
                return Self.response(for: request, statusCode: 404, json: "{}")
            }
        }
        let store = RemoteStore(client: client, loadPersistedState: false)

        let oldRefresh = Task { await store.refresh() }
        await fulfillment(of: [oldRequestsStarted], timeout: 1)
        store.removeMacLocally()

        let replacementRefresh = Task { await store.refresh() }
        await fulfillment(of: [replacementRequestsStarted], timeout: 1)
        oldResponseGate.open(permits: 2)
        let oldCompleted = await oldRefresh.value

        let joiningRefresh = Task { await store.refresh() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(recorder.count(of: "/api/v1/status"), 2)
        XCTAssertEqual(recorder.count(of: "/api/v1/apps"), 2)

        replacementResponseGate.open(permits: 2)
        let replacementCompleted = await replacementRefresh.value
        let joiningCompleted = await joiningRefresh.value

        XCTAssertFalse(oldCompleted)
        XCTAssertTrue(replacementCompleted)
        XCTAssertTrue(joiningCompleted)
        XCTAssertEqual(store.status?.hostName, "Replacement Mac")
        XCTAssertTrue(store.isConnected)
        XCTAssertEqual(recorder.count(of: "/api/v1/status"), 2)
        XCTAssertEqual(recorder.count(of: "/api/v1/apps"), 2)
        XCTAssertFalse(store.isLoading)
    }

    private func makeClient(
        handler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)
    ) -> APIClient {
        RefreshCancellationURLProtocol.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RefreshCancellationURLProtocol.self]
        return APIClient(
            baseURL: URL(string: "https://remote.example.com")!,
            token: "token",
            session: URLSession(configuration: configuration)
        )
    }

    private static func response(
        for request: URLRequest,
        statusCode: Int = 200,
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

    private static let statusJSON = #"{"ccSwitchVersion":"3.19.2","agentVersion":"0.3.0","hostName":"Mac","uptimeSeconds":1,"proxy":{"running":true,"runtimeState":"running","address":"127.0.0.1","port":15721,"activeConnections":0,"totalRequests":0,"successRequests":0,"failedRequests":0,"uptimeSeconds":1,"currentProvider":null,"lastError":null,"failoverCount":0},"takeoverActive":true,"connectedDevices":1,"connectedApps":[]}"#

    private static let runningProxyJSON = #"{"running":true,"runtimeState":"running","address":"127.0.0.1","port":15721,"activeConnections":0,"totalRequests":0,"successRequests":0,"failedRequests":0,"uptimeSeconds":1,"currentProvider":null,"lastError":null,"failoverCount":0}"#

    private static let staleDeviceCountStatusJSON = #"{"ccSwitchVersion":"3.19.2","agentVersion":"0.3.0","hostName":"Mac","uptimeSeconds":1,"proxy":{"running":true,"runtimeState":"running","address":"127.0.0.1","port":15721,"activeConnections":0,"totalRequests":0,"successRequests":0,"failedRequests":0,"uptimeSeconds":1,"currentProvider":null,"lastError":null,"failoverCount":0},"takeoverActive":true,"connectedDevices":10,"connectedApps":[]}"#

    private static let replacementStatusJSON = #"{"ccSwitchVersion":"3.19.2","agentVersion":"0.3.0","hostName":"Replacement Mac","uptimeSeconds":1,"proxy":{"running":true,"runtimeState":"running","address":"127.0.0.1","port":15721,"activeConnections":0,"totalRequests":0,"successRequests":0,"failedRequests":0,"uptimeSeconds":1,"currentProvider":null,"lastError":null,"failoverCount":0},"takeoverActive":true,"connectedDevices":1,"connectedApps":[]}"#

    private static let pairedStatusJSON = #"{"ccSwitchVersion":"3.19.2","agentVersion":"0.3.0","hostName":"Paired Mac","uptimeSeconds":1,"proxy":{"running":true,"runtimeState":"running","address":"127.0.0.1","port":15721,"activeConnections":0,"totalRequests":0,"successRequests":0,"failedRequests":0,"uptimeSeconds":1,"currentProvider":null,"lastError":null,"failoverCount":0},"takeoverActive":true,"connectedDevices":1,"connectedApps":[]}"#

    private static let pairResponseJSON = #"{"deviceId":"replacement-device","token":"replacement-token","hostName":"Paired Mac","baseURL":"https://new.example.com","pairedAt":"2026-08-12T01:00:00Z"}"#

    private static let oldProviderJSON = #"[{"id":"old-provider","name":"Old Provider","providerType":"custom","enabled":true,"active":true,"notes":null,"usage":{"state":"never","items":[],"lastRefresh":null,"error":null},"health":{"status":"unknown","latencyMs":null,"httpStatus":null,"error":null,"lastCheck":null,"retryCount":null,"model":null,"endpoint":null}}]"#

    private static let oldEventJSON = #"[{"id":"old-event","timestamp":"2026-08-12T00:00:00Z","app":"codex","fromProvider":null,"toProvider":"old-provider","reason":"old","retries":0,"result":"success"}]"#

    private static let twoAppsJSON = #"[{"id":"codex","name":"Codex","supportsSwitching":true,"supportsProxy":true,"supportsFailover":true},{"id":"claude","name":"Claude","supportsSwitching":true,"supportsProxy":true,"supportsFailover":true}]"#

    private static let failoverJSON = #"{"enabled":false,"proxyEnabled":true,"takeoverEnabled":true,"queue":[],"currentProvider":null,"activeFailoverState":"disabled","prerequisiteStatus":{"proxyRunning":true,"takeoverEnabled":true,"queueConfigured":false,"ready":false,"reasons":[]},"circuitBreaker":{"failureThreshold":3,"successThreshold":2,"timeoutSeconds":60,"errorRateThreshold":0.5,"minimumRequests":5}}"#
}

private final class RefreshCancellationURLProtocol: URLProtocol {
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

private final class RefreshRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedPaths: [String] = []

    var paths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedPaths
    }

    @discardableResult
    func record(_ path: String) -> Int {
        lock.lock()
        recordedPaths.append(path)
        let occurrence = recordedPaths.count { $0 == path }
        lock.unlock()
        return occurrence
    }

    func count(of path: String) -> Int {
        paths.count { $0 == path }
    }
}

private final class RefreshResponseGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)

    func wait() {
        semaphore.wait()
    }

    func open(permits: Int) {
        for _ in 0..<permits {
            semaphore.signal()
        }
    }
}
