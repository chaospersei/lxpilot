#if LXPILOT_PRIVATE
import Foundation

package enum VPNOnlyError: LocalizedError, Equatable {
    case invalidDomain(String), invalidAddress(String), conflict(String), unsupported(String)

    // Keep profile and policy values out of the application's error banner.
    package var errorDescription: String? {
        switch self {
        case .invalidDomain:
            tr("Проверьте домены в списке «Только через VPN».")
        case .invalidAddress:
            tr("Проверьте IP-адреса и подсети в списке «Только через VPN».")
        case .conflict("outbound tag"):
            tr("Проверьте имена узлов в профиле. У каждого узла должно быть уникальное имя, а выбранный выход должен существовать.")
        case .conflict:
            tr("Не удалось подготовить защиту. Проверьте связи между узлами и пересечения защищённых адресов с адресами серверов и TUN.")
        case .unsupported("endpoint"):
            tr("Для защиты нужен маршрут без WireGuard и других узлов из endpoints. Выберите профиль с выходом через прокси.")
        case .unsupported("direct"):
            tr("В выбранном маршруте есть прямой выход. Для защиты выберите группу, в которой все узлы используют прокси.")
        case .unsupported("services"):
            tr("Для защиты выберите профиль без раздела services.")
        case .unsupported("unsafe outbound"):
            tr("Узел запрашивает доступ к файлам или внешним программам. Для защиты выберите другой профиль.")
        case .unsupported("VPN"), .unsupported("outbound"), .unsupported("outbounds"):
            tr("Для защиты выберите профиль с поддерживаемым прокси, например VLESS или SOCKS.")
        case .unsupported("IPv6 unavailable"):
            tr("В списке только адреса IPv6, а в текущей сети IPv6 недоступен.")
        case .unsupported("home"):
            tr("Проверьте настройки LxWrt. Для автоперехода в списке должны быть только домены.")
        case .unsupported("road profile"):
            tr("Для совместной работы включите управляемый TUN и сопряжённую службу, выключите системный прокси и проверьте профиль.")
        case .unsupported("road unavailable"):
            tr("Маршрут защиты изменился. Обычный VPN не запущен.")
        case .unsupported:
            tr("Не удалось подготовить защиту. Проверьте профиль и список «Только через VPN».")
        }
    }
}

struct GuardPrefix {
    let bytes: [UInt8]
    let length: Int

    init(_ raw: String) throws {
        guard !raw.utf8.contains(0), let value = ConfigBuilder.normalizedCIDR(raw) else {
            throw VPNOnlyError.invalidAddress(raw)
        }
        let parts = value.split(separator: "/")
        let width = value.contains(":") ? 16 : 4
        var data = [UInt8](repeating: 0, count: width)
        guard inet_pton(width == 16 ? AF_INET6 : AF_INET, String(parts[0]), &data) == 1,
              let bits = Int(parts[1]), bits > 0 else { throw VPNOnlyError.invalidAddress(raw) }
        for i in data.indices {
            data[i] &= UInt8.max << min(8, max(0, 8 * (i + 1) - bits))
        }
        bytes = data
        length = bits
    }

    var cidr: String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        _ = inet_ntop(bytes.count == 4 ? AF_INET : AF_INET6, bytes, &buffer, socklen_t(buffer.count))
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) + "/\(length)"
    }

    func overlaps(_ other: Self) -> Bool {
        guard bytes.count == other.bytes.count else { return false }
        let bits = min(length, other.length)
        return bytes.indices.allSatisfy { i in
            (bytes[i] ^ other.bytes[i]) & (UInt8.max << min(8, max(0, 8 * (i + 1) - bits))) == 0
        }
    }
}

/// One policy for all profiles. Decoding must validate the same invariants as editing.
package struct VPNOnlyPolicy: Codable, Equatable, Sendable {
    package let domains: [String]
    package let addresses: [String]
    package var isEmpty: Bool { domains.isEmpty && addresses.isEmpty }
    package static let pools = ["198.19.0.0/16", "fd7a:6c78:7069:1::/64"]

    package init(domains: [String] = [], addresses: [String] = []) throws {
        let names = Set(try domains.map(Self.domain))
        self.domains = names.filter { name in
            var rest = name[...]
            while let dot = rest.firstIndex(of: ".") {
                rest = rest[rest.index(after: dot)...]
                if names.contains(String(rest)) { return false }
            }
            return true
        }.sorted()
        let reserved = try (Self.pools + ["198.18.0.0/16", "2001:2::/48", "127.0.0.0/8", "::1/128"]).map(GuardPrefix.init)
        var nets = [GuardPrefix]()
        for raw in addresses {
            let net = try GuardPrefix(raw)
            guard !reserved.contains(where: net.overlaps) else { throw VPNOnlyError.conflict(raw) }
            if nets.contains(where: { $0.length <= net.length && $0.overlaps(net) }) { continue }
            nets.removeAll(where: net.overlaps)
            nets.append(net)
        }
        self.addresses = nets.map(\.cidr).sorted()
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(domains: c.decode([String].self, forKey: .domains),
                      addresses: c.decode([String].self, forKey: .addresses))
    }

    package static func domain(_ raw: String) throws -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        guard !name.contains(where: { "/:@?#%[]\\".contains($0) || $0.isWhitespace || $0.isNewline }),
              !name.utf8.contains(0), let host = URL(string: "https://" + name)?.host?.lowercased(),
              host.utf8.count <= 253 else { throw VPNOnlyError.invalidDomain(raw) }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1, labels.last?.contains(where: { $0.isLetter }) == true,
              labels.allSatisfy({ label in
                  (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                  label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
              }) else { throw VPNOnlyError.invalidDomain(raw) }
        return host
    }

    package func protects(_ host: String) -> Bool {
        guard let name = try? Self.domain(host) else { return false }
        return domains.contains { name == $0 || name.hasSuffix("." + $0) }
    }

    package func save(to file: URL) throws {
        try VPNOnlyStorage.write(self, to: file)
    }

    package static func load(from file: URL) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }
}

enum VPNOnlyStorage {
    static func write(_ value: some Encodable, to file: URL) throws {
        let staging = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let manager = FileManager.default
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent("data")
        try JSONEncoder().encode(value).write(to: temporary, options: .withoutOverwriting)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        guard rename(temporary.path, file.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
#endif
