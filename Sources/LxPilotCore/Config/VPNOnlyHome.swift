#if LXPILOT_PRIVATE
import Foundation

/// The saved connection and the session copy are separate from AppSettings and the routing policy.
package struct VPNOnlyHomeAccess: Codable, Equatable, Sendable {
    package let gateway: String
    package let port: String
    package let fingerprint: String
    package let token: String

    package init?(gateway: String, port: String, fingerprint: String, token: String) {
        guard let router = VPNOnlyHome(gateway: gateway, port: port, fingerprint: fingerprint),
              VPNOnlyHome.validToken(token) else { return nil }
        self.gateway = gateway
        self.port = port
        self.fingerprint = router.fingerprint
        self.token = token
    }

    package var router: VPNOnlyHome? {
        guard VPNOnlyHome.validToken(token) else { return nil }
        return VPNOnlyHome(gateway: gateway, port: port, fingerprint: fingerprint)
    }
}

/// Evidence for the private diagnostics window. No result authorizes a PF or TUN change.
package struct VPNOnlyHome: Sendable {
    package enum Status: Error, Equatable, Sendable {
        case away, unreachable, timedOut, unauthorized, unsupportedAPI, invalid, inactive, dnsMissing
        case missing(String), verifying, matches(String)
    }

    package struct Path: Sendable, Equatable {
        package let gateway: String
        package let device: String

        package init?(route: String) {
            let fields = route.split(separator: "\n").map { $0.split(whereSeparator: \.isWhitespace) }
            guard let gateway = fields.first(where: { $0.first == "gateway:" && $0.count == 2 })?.last,
                  let device = fields.first(where: { $0.first == "interface:" && $0.count == 2 })?.last,
                  device.hasPrefix("en"), UInt32(device.dropFirst(2)) != nil else { return nil }
            self.gateway = String(gateway)
            self.device = String(device)
        }
    }

    package let gateway: String
    package let fingerprint: String
    package let url: URL

    package init?(gateway: String, port: String, fingerprint: String) {
        let pin = fingerprint.replacingOccurrences(of: ":", with: "").lowercased()
        guard Self.validEndpoint(gateway, port: port),
              pin.count == 64, pin.allSatisfy(\.isHexDigit),
              let url = URL(string: "https://\(gateway):\(port)/api/lxpilot/guard") else { return nil }
        self.gateway = gateway
        self.fingerprint = pin
        self.url = url
    }

    package static func validEndpoint(_ gateway: String, port: String) -> Bool {
        guard let ip = try? GuardPrefix(gateway), ip.cidr == gateway + "/32",
              let number = UInt16(port), number > 0, String(number) == port else { return false }
        return ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"].contains {
            (try? GuardPrefix($0).overlaps(ip)) == true
        }
    }

    package static func validToken(_ token: String) -> Bool {
        token.utf8.count == 64 && token.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// The same authenticated snapshot feeds both import and diagnostics.
    package struct Snapshot: Sendable {
        private struct Report: Decodable, Sendable {
            let api_version: Int
            let available: Bool
            let revision: String
            let warning: String?
            let tun_running: Bool
            let interface: String?
            let fakeip: Bool
            let dns_managed: Bool
            let dns_access: Bool?
            let domains: [String]
            let addresses: [String]
        }

        private let report: Report
        package let policy: VPNOnlyPolicy
        package var revision: String { report.revision }
        package var dnsAccess: Bool { report.dns_access == true }

        /// A legacy read token is sufficient for preview, never for a DNS handoff.
        package func homeRevision(for local: VPNOnlyPolicy) -> String? {
            guard dnsAccess, !local.domains.isEmpty, local.addresses.isEmpty,
                  case .matches(let id) = assess(local),
                  id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
            return id
        }

        package init(_ data: Data) throws(Status) {
            guard data.count <= 131072, let row = try? JSONDecoder().decode(Report.self, from: data) else {
                throw .invalid
            }
            guard row.api_version == 1 else { throw .unsupportedAPI }
            let empty = row.domains.isEmpty && row.addresses.isEmpty
            guard (empty && row.revision.isEmpty) ||
                    (row.revision.utf8.count == 16 && row.revision.allSatisfy(\.isHexDigit)),
                  row.addresses.count + row.domains.count <= 256,
                  let list = try? VPNOnlyPolicy(domains: row.domains, addresses: row.addresses) else { throw .invalid }
            report = row
            policy = list
        }

        package func assess(_ local: VPNOnlyPolicy) -> Status {
            guard !local.isEmpty else { return .invalid }
            guard !policy.isEmpty, report.available, report.warning == nil, report.tun_running,
                  report.interface?.isEmpty == false else { return .inactive }
            if !local.domains.isEmpty && (!report.fakeip || !report.dns_managed) { return .dnsMissing }
            for domain in local.domains where !policy.protects(domain) { return .missing(domain) }
            let nets = policy.addresses.compactMap { try? GuardPrefix($0) }
            for address in local.addresses {
                guard let target = try? GuardPrefix(address),
                      nets.contains(where: { $0.length <= target.length && $0.overlaps(target) }) else {
                    return .missing(address)
                }
            }
            return .matches(revision)
        }
    }

    /// Require consecutive observations of the same path and revision. Drop evidence on any failure.
    package struct Monitor: Sendable {
        private var previous: Path?
        private var revision: String?
        package init() {}

        package mutating func record(_ status: Status, before: Path?, after: Path?) -> Status {
            guard let before, before == after else {
                self = Monitor()
                return .away
            }
            guard case .matches(let current) = status else {
                self = Monitor()
                return status
            }
            let stable = previous == before && current == revision
            previous = before
            revision = current
            return stable ? status : .verifying
        }
    }
}
#endif
