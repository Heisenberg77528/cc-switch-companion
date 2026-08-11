import XCTest
@testable import CCSwitchRemote

final class HealthCapabilityTests: XCTestCase {
    func testExplicitHealthCapabilityIsDecoded() throws {
        let provider = try decodeProvider(
            providerType: "custom",
            supportsHealthCheck: false
        )

        XCTAssertFalse(provider.supportsHealthCheck)
        XCTAssertEqual(
            provider.healthCheckUnavailableMessage,
            "此供应商无法单独探测。以下来自 CC Switch 的实际转发记录，并非实时检测。"
        )
    }

    func testLegacyOfficialProviderSafelyDisablesHealthCheck() throws {
        let provider = try decodeProvider(providerType: "official")

        XCTAssertFalse(provider.supportsHealthCheck)
        XCTAssertEqual(
            provider.healthCheckUnavailableMessage,
            "官方 OAuth 无法单独探测。以下来自 CC Switch 的实际转发记录，并非实时检测。"
        )
    }

    func testLegacyNonOfficialProviderKeepsHealthCheckAvailable() throws {
        let provider = try decodeProvider(providerType: "custom")

        XCTAssertTrue(provider.supportsHealthCheck)
    }

    func testProviderReplacementPreservesHealthCapability() throws {
        let provider = try decodeProvider(
            providerType: "custom",
            supportsHealthCheck: false
        )

        XCTAssertFalse(provider.replacing(active: true).supportsHealthCheck)
    }

    func testOfficialUnsupportedErrorIsExplanatoryRatherThanFailure() {
        XCTAssertEqual(
            localizedHealthError(
                "Official providers do not expose a reachability-check target"
            ),
            "官方 OAuth 服务不支持独立健康检查，以实际请求状态为准。"
        )
    }

    func testPassiveHealthErrorUsesActualRequestLanguage() {
        XCTAssertEqual(
            localizedPassiveHealthError("上游连接失败"),
            "失败原因：未能建立上游连接"
        )
        XCTAssertEqual(
            localizedPassiveHealthError("HTTP 429 Too Many Requests"),
            "失败原因：供应商限流"
        )
        XCTAssertEqual(
            localizedPassiveHealthError("上游错误 (状态码 500)"),
            "失败原因：上游请求失败"
        )
    }

    func testPassiveHealthStatusDescribesRequestHistory() {
        XCTAssertEqual(localizedPassiveHealth("healthy"), "上次转发成功")
        XCTAssertEqual(localizedPassiveHealth("slow"), "存在连续失败记录")
        XCTAssertEqual(localizedPassiveHealth("unavailable"), "连续转发失败")
        XCTAssertEqual(localizedPassiveHealth("unknown"), "暂无转发记录")
    }

    func testPassiveFailureStatusControlsTimestampEvenWithoutRetryCount() {
        XCTAssertTrue(passiveHealthIndicatesFailure("unavailable", retryCount: nil))
        XCTAssertTrue(passiveHealthIndicatesFailure("slow", retryCount: 0))
        XCTAssertTrue(passiveHealthIndicatesFailure("healthy", retryCount: 2))
        XCTAssertFalse(passiveHealthIndicatesFailure("healthy", retryCount: nil))
    }

    func testPassiveObservationTimestampUsesHistoryLanguage() throws {
        let referenceDate = try XCTUnwrap(
            ISO8601DateFormatter().date(from: "2026-08-12T01:00:00Z")
        )

        XCTAssertEqual(
            formattedPassiveObservationText(
                "2026-08-12T00:59:30Z",
                relativeTo: referenceDate,
                hasFailures: true
            ),
            "最后失败：刚刚"
        )
        XCTAssertEqual(
            formattedPassiveObservationText(
                "2026-08-11T19:00:00Z",
                relativeTo: referenceDate,
                hasFailures: true
            ),
            "最后失败：6小时前"
        )
    }

    private func decodeProvider(
        providerType: String,
        supportsHealthCheck: Bool? = nil
    ) throws -> Provider {
        var object: [String: Any] = [
            "id": "provider",
            "name": "Provider",
            "providerType": providerType,
            "enabled": true,
            "active": true,
            "usage": [
                "state": "never",
                "items": [],
                "lastRefresh": NSNull(),
                "error": NSNull(),
            ],
            "health": [
                "status": "unknown",
                "latencyMs": NSNull(),
                "httpStatus": NSNull(),
                "error": NSNull(),
                "lastCheck": NSNull(),
                "retryCount": NSNull(),
                "model": NSNull(),
                "endpoint": NSNull(),
            ],
        ]
        if let supportsHealthCheck {
            object["supportsHealthCheck"] = supportsHealthCheck
        }
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(Provider.self, from: data)
    }
}
