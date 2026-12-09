import Foundation

// The desktop builds of sing-box-lx keep `with_clash_api`; this is the data plane the UI reads:
// groups, delays, connections, traffic totals, logs and the Rule/Global/Direct mode.

package struct ClashDelay: Decodable {
    package let delay: Int
}

package struct ClashProxyInfo: Decodable {
    package let type: String
    package let now: String?
    package let all: [String]?
    package let history: [ClashDelay]?
}

package struct ClashProxiesResponse: Decodable {
    package let proxies: [String: ClashProxyInfo]
}

package struct ClashConfigResponse: Decodable {
    package let mode: String?
    package let modeList: [String]?

    package enum CodingKeys: String, CodingKey {
        case mode
        case modeList = "mode-list"
    }
}

package struct ClashConnectionMeta: Decodable, Equatable {
    package let network: String?
    package let type: String?
    package let sourceIP: String?
    package let sourcePort: String?
    package let destinationIP: String?
    package let destinationPort: String?
    package let host: String?
    package let processPath: String?
}

package struct ClashConnection: Decodable, Identifiable, Equatable {
    package let id: String
    package let metadata: ClashConnectionMeta
    package let upload: Int64?
    package let download: Int64?
    package let chains: [String]?
    package let rule: String?
    package let rulePayload: String?
    package let start: String?   // RFC 3339, from the core

    // Format styles are values and safe to share; `ISO8601DateFormatter` is a class and is not.
    private static let isoFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let iso = Date.ISO8601FormatStyle()

    package var startDate: Date? {
        guard let start else { return nil }
        return (try? Self.isoFractional.parse(start)) ?? (try? Self.iso.parse(start))
    }
    package var totalBytes: Int64 { (upload ?? 0) + (download ?? 0) }

    /// The domain when the core knows it, the address otherwise.
    package var hostOnly: String { (metadata.host?.isEmpty == false ? metadata.host : metadata.destinationIP) ?? "—" }
    package var portSuffix: String {
        guard let port = metadata.destinationPort, !port.isEmpty else { return "" }
        return ":\(port)"
    }
    /// An IPv6 address is bracketed before a port, or the two cannot be told apart.
    package var hostLabel: String { hostOnly.contains(":") && !portSuffix.isEmpty ? "[\(hostOnly)]" : hostOnly }
    package var hostText: String { hostLabel + portSuffix }
    package var networkText: String { (metadata.network ?? "").uppercased() }
    package var chainText: String { (chains ?? []).reversed().joined(separator: " → ") }
    package var ruleText: String {
        let r = rule ?? ""
        if let payload = rulePayload, !payload.isEmpty { return "\(r) (\(payload))" }
        return r
    }
    package var processText: String {
        guard let path = metadata.processPath, !path.isEmpty else { return "" }
        return (path as NSString).lastPathComponent
    }
}

package struct ClashConnectionsResponse: Decodable {
    package let downloadTotal: Int64
    package let uploadTotal: Int64
    package let connections: [ClashConnection]?
    package let memory: Int64?
}

package struct ClashLog: Decodable {
    package let type: String
    package let payload: String
}

private struct ClashMessage: Decodable {
    let message: String?
}

package struct ClashAPI {
    package let port: Int
    package let secret: String

    package init(port: Int, secret: String) {
        self.port = port
        self.secret = secret
    }

    /// Loopback only: never route these requests through the system proxy we may have just set.
    package static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 10
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    package static func encode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private func makeRequest(_ path: String, method: String = "GET", body: Data? = nil, timeout: TimeInterval = 10) throws -> URLRequest {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            throw AppError(tr("Некорректный адрес Clash API: \(path)"))
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        if !secret.isEmpty { request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    @discardableResult
    private func send(_ path: String, method: String = "GET", body: Data? = nil, timeout: TimeInterval = 10) async throws -> Data {
        let request = try makeRequest(path, method: method, body: body, timeout: timeout)
        let (data, response) = try await ClashAPI.session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let message = (try? JSONDecoder().decode(ClashMessage.self, from: data))?.message
            throw AppError(message ?? "Clash API: HTTP \(code)")
        }
        return data
    }

    package func isAlive() async -> Bool {
        (try? await send("/version", timeout: 2)) != nil
    }

    /// Something answers HTTP on the port, ours or not: a foreign core rejects our secret with 401,
    /// which `isAlive` would report as "nobody there".
    package func reachable() async -> Bool {
        guard let request = try? makeRequest("/version", timeout: 2),
              let (_, response) = try? await ClashAPI.session.data(for: request) else { return false }
        return response is HTTPURLResponse
    }

    package func proxies() async throws -> ClashProxiesResponse {
        try JSONDecoder().decode(ClashProxiesResponse.self, from: try await send("/proxies"))
    }

    package func config() async throws -> ClashConfigResponse {
        try JSONDecoder().decode(ClashConfigResponse.self, from: try await send("/configs"))
    }

    package func setMode(_ mode: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["mode": mode])
        try await send("/configs", method: "PATCH", body: body)
    }

    /// Blocking variant for the quit path, where nothing can be awaited.
    package func setModeSync(_ mode: String) {
        guard let body = try? JSONSerialization.data(withJSONObject: ["mode": mode]),
              let request = try? makeRequest("/configs", method: "PATCH", body: body, timeout: 2) else { return }
        let done = DispatchSemaphore(value: 0)
        ClashAPI.session.dataTask(with: request) { _, _, _ in done.signal() }.resume()
        _ = done.wait(timeout: .now() + 3)
    }

    package func select(group: String, proxy: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["name": proxy])
        try await send("/proxies/\(ClashAPI.encode(group))", method: "PUT", body: body)
    }

    /// Tests every member of a group; returns tag → delay in ms for the ones that answered.
    package func groupDelay(_ group: String, url: String, timeoutMs: Int = 5000) async throws -> [String: Int] {
        let path = "/group/\(ClashAPI.encode(group))/delay?url=\(ClashAPI.encode(url))&timeout=\(timeoutMs)"
        let data = try await send(path, timeout: 40)
        return try JSONDecoder().decode([String: Int].self, from: data)
    }

    package func proxyDelay(_ proxy: String, url: String, timeoutMs: Int = 5000) async throws -> Int {
        let path = "/proxies/\(ClashAPI.encode(proxy))/delay?url=\(ClashAPI.encode(url))&timeout=\(timeoutMs)"
        let data = try await send(path, timeout: 20)
        return try JSONDecoder().decode(ClashDelay.self, from: data).delay
    }

    package func connections() async throws -> ClashConnectionsResponse {
        try JSONDecoder().decode(ClashConnectionsResponse.self, from: try await send("/connections"))
    }

    package func closeConnection(_ id: String) async throws {
        try await send("/connections/\(ClashAPI.encode(id))", method: "DELETE")
    }

    package func closeAllConnections() async throws {
        try await send("/connections", method: "DELETE")
    }

    /// Drops the DNS answers the core has cached, in memory and in its cache file; with a TUN
    /// inbound the core flushes the system resolver's cache as well. FakeIP is not touched.
    package func flushDNSCache() async throws {
        try await send("/cache/dns/flush", method: "POST")
    }

    /// Long-lived stream of the core's log (one JSON object per line).
    package func logLines(level: String) -> AsyncThrowingStream<ClashLog, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let request = try self.makeRequest("/logs?level=\(ClashAPI.encode(level))", timeout: 86_400)
                    let (bytes, _) = try await ClashAPI.session.bytes(for: request)
                    for try await line in bytes.lines {
                        guard let data = line.data(using: .utf8),
                              let entry = try? JSONDecoder().decode(ClashLog.self, from: data) else { continue }
                        continuation.yield(entry)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
