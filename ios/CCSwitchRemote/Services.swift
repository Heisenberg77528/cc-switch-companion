import Foundation
import Security

enum RemoteError: LocalizedError, Equatable {
    case message(String)
    case network(String)
    case authentication(String)
    case remoteUnauthorized(String)
    case forbidden(String)
    case server(String)
    case malformedData

    var errorDescription: String? {
        switch self {
        case .message(let value), .network(let value), .authentication(let value),
             .remoteUnauthorized(let value),
             .forbidden(let value), .server(let value):
            return value
        case .malformedData:
            return "Mac Agent 返回了无法识别的数据，请确认 Mac Agent 与 iPhone App 版本一致。"
        }
    }

    var marksConnectionOffline: Bool {
        switch self {
        case .network, .authentication, .remoteUnauthorized:
            return true
        case .message, .forbidden, .server, .malformedData:
            return false
        }
    }
}

enum Keychain {
    static func save(_ value: String, key: String) throws {
        let data = Data(value.utf8)
        let query = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrAccount: key
        ] as CFDictionary
        let attributes = [
            kSecValueData: data
        ] as CFDictionary
        var status = SecItemUpdate(query, attributes)
        if status == errSecItemNotFound {
            status = SecItemAdd([
                kSecClass: kSecClassGenericPassword,
                kSecAttrAccount: key,
                kSecValueData: data,
                kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ] as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw RemoteError.message("无法将配对凭据安全保存到 iPhone 钥匙串。")
        }
    }

    static func load(_ key: String) -> String? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass: kSecClassGenericPassword,
            kSecAttrAccount: key,
            kSecReturnData: true
        ] as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func delete(_ key: String) -> Bool {
        let status = SecItemDelete([
            kSecClass: kSecClassGenericPassword,
            kSecAttrAccount: key,
        ] as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

struct APIClient {
    let baseURL: URL
    let token: String?
    private let session: URLSession

    private static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 60
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    init(baseURL: URL, token: String?, session: URLSession = APIClient.sharedSession) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
    }

    static func validatedBaseURL(_ value: String) throws -> URL {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            throw RemoteError.message("请输入完整的服务器地址，例如 http://192.168.1.20:17890。")
        }
        components.scheme = scheme
        while components.path.count > 1 && components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        guard let url = components.url else {
            throw RemoteError.message("服务器地址无效，请检查后重试。")
        }
        return url
    }

    static func path(_ components: String...) -> String {
        "/" + components.map(percentEncodedPathComponent).joined(separator: "/")
    }

    private static func percentEncodedPathComponent(_ component: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return component.addingPercentEncoding(withAllowedCharacters: allowed) ?? component
    }

    func request<T: Decodable>(
        _ path: String,
        method: String = "GET",
        body: (any Encodable)? = nil,
        timeout: TimeInterval = 15,
        notFoundMessage: String? = nil
    ) async throws -> T {
        let data = try await responseData(
            path,
            method: method,
            body: body,
            timeout: timeout,
            notFoundMessage: notFoundMessage
        )
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw RemoteError.malformedData
        }
    }

    func requestNoContent(
        _ path: String,
        method: String = "DELETE",
        body: (any Encodable)? = nil,
        timeout: TimeInterval = 15,
        notFoundMessage: String? = nil
    ) async throws {
        _ = try await responseData(
            path,
            method: method,
            body: body,
            timeout: timeout,
            notFoundMessage: notFoundMessage
        )
    }

    private func responseData(
        _ path: String,
        method: String,
        body: (any Encodable)?,
        timeout: TimeInterval,
        notFoundMessage: String?
    ) async throws -> Data {
        var request = URLRequest(url: try endpointURL(for: path))
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            do {
                request.httpBody = try JSONEncoder().encode(AnyEncodable(body))
            } catch {
                throw RemoteError.message("无法生成请求数据，请更新 App 后重试。")
            }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            if error.code == .cancelled {
                throw CancellationError()
            }
            throw RemoteError.network(Self.message(for: error, host: baseURL.host ?? "Mac"))
        } catch {
            throw RemoteError.network("无法联系 Mac：\(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw RemoteError.server("服务器响应无效，请检查 Mac Agent 是否正常运行。")
        }
        if http.statusCode == 404, let notFoundMessage {
            throw RemoteError.server(notFoundMessage)
        }
        guard 200..<300 ~= http.statusCode else {
            let envelope = try? JSONDecoder().decode(APIError.self, from: data)
            let errorBody = envelope?.error
            let message = Self.message(for: http.statusCode, error: errorBody)
            if http.statusCode == 401 {
                let serverMessage = errorBody?.message
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() ?? ""
                if errorBody?.code == "unauthorized",
                   serverMessage.contains("invalid or revoked token") {
                    throw RemoteError.remoteUnauthorized(message)
                }
                throw RemoteError.authentication(message)
            }
            if http.statusCode == 403 {
                throw RemoteError.forbidden(message)
            }
            throw RemoteError.server(message)
        }
        return data
    }

    private func endpointURL(for path: String) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw RemoteError.message("服务器地址无效，请重新配对。")
        }
        let relativePath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let basePath = components.percentEncodedPath == "/"
            ? ""
            : components.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.percentEncodedPath = "/" + [basePath, relativePath]
            .filter { !$0.isEmpty }
            .joined(separator: "/")
        guard let url = components.url else {
            throw RemoteError.message("无法生成请求地址，请检查服务器地址。")
        }
        return url
    }

    static func message(for error: URLError, host: String) -> String {
        let normalizedHost = host
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let isTailscaleHost = normalizedHost.hasSuffix(".ts.net")

        if isTailscaleHost {
            switch error.code {
            case .timedOut, .cannotFindHost, .cannotConnectToHost,
                 .dnsLookupFailed, .networkConnectionLost:
                return "无法通过 Tailscale 连接这台 Mac。请打开 iPhone 上的 Tailscale，确认状态为“已连接”并与 Mac 登录同一个 Tailnet，然后返回重试。"
            default:
                break
            }
        }

        switch error.code {
        case .timedOut:
            return "连接超时。请确认 Mac Agent 正在运行，并且本机可以访问 \(host)。"
        case .notConnectedToInternet:
            return "当前网络不可用。请确认 iPhone 已联网；局域网连接还需在系统设置中允许本 App 访问本地网络。"
        case .cannotFindHost, .cannotConnectToHost:
            return "无法连接 \(host)。请检查服务器地址、Mac 防火墙以及 Agent 是否仍在运行。"
        case .networkConnectionLost:
            return "与 Mac 的连接已中断，请检查 Wi-Fi、蜂窝网络或 VPN 后重试。"
        case .appTransportSecurityRequiresSecureConnection:
            return "iOS 已阻止该连接。远程访问请使用有效的 HTTPS 地址；局域网可使用 HTTP 地址。"
        case .secureConnectionFailed, .serverCertificateHasBadDate,
             .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid:
            return "无法验证服务器的 HTTPS 证书，请检查证书、域名和系统时间。"
        case .cancelled:
            return "连接已取消。"
        default:
            return "网络错误：\(error.localizedDescription)"
        }
    }

    static func message(for statusCode: Int, error: ErrorBody?) -> String {
        let serverMessage = error?.message.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowercasedMessage = serverMessage.lowercased()

        if statusCode == 401 {
            if lowercasedMessage.contains("pairing code expired") {
                return "配对码已过期，请在 Mac Agent 中获取新的配对码。"
            }
            if lowercasedMessage.contains("invalid pairing code") {
                return "这组配对码与当前 Mac Agent 不一致，可能已被其他设备使用，或 Agent 已重启。请在 Mac 重新生成配对码，并只使用本次输出的二维码。"
            }
            return "配对凭据已失效或被撤销，请重新配对这台 Mac。"
        }

        switch error?.code {
        case "invalid_device_name":
            return "设备名称必须包含 1 到 80 个字符。"
        case "unsupported_app":
            return "当前 Mac Agent 不支持这个应用。"
        case "switch_unsupported":
            return "这个应用使用叠加式供应商配置，不能直接切换供应商。"
        case "failover_prerequisites_missing":
            return "无法启用自动故障转移，请先启动代理、开启应用接管并配置供应商队列。"
        case "queue_required":
            return "自动故障转移开启时不能清空队列，请先关闭自动故障转移。"
        case "cannot_revoke_current_device":
            return "不能从设备列表撤销当前 iPhone。请使用设置页底部的“撤销此设备并移除 Mac”。"
        case "proxy_managed_by_cc_switch_desktop":
            return "本地代理由 Mac 上的 CC Switch 主应用管理。请在 Mac 的 CC Switch 中关闭代理。"
        case "proxy_status_unknown":
            return "暂时无法确认 Mac 上的本地代理状态，请刷新后重试。"
        case "invalid_queue":
            return "故障转移队列包含不存在的供应商，请刷新后重试。"
        case "app_required":
            return "请求中缺少应用信息，请更新 App 后重试。"
        case "not_found":
            return "请求的应用、供应商或设备不存在，请刷新后重试。"
        case "forbidden":
            return "Mac Agent 拒绝了当前网络的访问，请检查远程访问设置。"
        case "cc_switch_error":
            return serverMessage.isEmpty ? "Mac 上的 CC Switch 操作失败。" : "Mac 上的 CC Switch 操作失败：\(serverMessage)"
        case "internal_error":
            return "Mac Agent 发生内部错误，请查看 Agent 日志。"
        default:
            break
        }

        switch statusCode {
        case 400:
            return serverMessage.isEmpty ? "请求内容无效，请检查输入后重试。" : "请求内容无效：\(serverMessage)"
        case 403:
            return "Mac Agent 拒绝了当前访问，请检查网络与 Agent 设置。"
        case 404:
            return "请求的功能或数据不存在，请刷新后重试。"
        case 409:
            return serverMessage.isEmpty ? "当前状态不允许执行此操作。" : "当前状态不允许执行此操作：\(serverMessage)"
        case 502:
            return serverMessage.isEmpty ? "Mac Agent 无法完成 CC Switch 操作。" : "Mac Agent 无法完成操作：\(serverMessage)"
        default:
            return serverMessage.isEmpty ? "请求失败（HTTP \(statusCode)）。" : "请求失败：\(serverMessage)"
        }
    }
}

private struct AnyEncodable: Encodable {
    let value: any Encodable
    init(_ value: any Encodable) { self.value = value }
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}
