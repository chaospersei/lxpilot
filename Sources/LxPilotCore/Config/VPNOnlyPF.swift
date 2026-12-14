#if LXPILOT_PRIVATE
import Foundation

/// Fragment for a dedicated filter anchor. No state flush, global pass or interface wildcard.
package enum VPNOnlyPF {
    package static let homePools = ["198.18.0.0/16", "2001:2::/48"]

    /// Check both sides (including translated addresses) of numeric pfctl -ss output.
    /// Refuse ambiguous formats instead of assuming an old state cannot bypass us.
    package struct StateCheck {
        private let protected: [GuardPrefix]

        package init(_ policy: VPNOnlyPolicy, includeHome: Bool) throws {
            var targets = policy.addresses
            if !policy.domains.isEmpty { targets += VPNOnlyPolicy.pools }
            if includeHome { targets += VPNOnlyPF.homePools }
            protected = try targets.map(GuardPrefix.init)
        }

        package func allows(_ line: String) -> Bool {
            let words = line.split(whereSeparator: \.isWhitespace)
            if words.isEmpty { return true }
            guard let arrow = words.firstIndex(where: { $0 == "->" || $0 == "<-" }),
                  arrow >= 3, arrow + 1 < words.count else { return false }
            for index in 2..<words.count where index != arrow {
                let word = words[index]
                if word == "->" || word == "<-" { return false }
                var ip = word.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
                if ip.hasPrefix("["), let end = ip.firstIndex(of: "]") {
                    ip = String(ip[ip.index(after: ip.startIndex)..<end])
                } else if let end = ip.firstIndex(of: "[") {
                    ip = String(ip[..<end])
                } else if ip.contains("."), ip.filter({ $0 == ":" }).count == 1 {
                    ip = String(ip.prefix { $0 != ":" })
                }
                ip = String(ip.prefix { $0 != "%" })
                guard let address = try? GuardPrefix(ip) else {
                    // A state may end in protocol status text, e.g. ESTABLISHED:ESTABLISHED.
                    if index <= arrow + 1 || word.hasPrefix("(") || word.hasSuffix(")") { return false }
                    continue
                }
                if protected.contains(where: { $0.overlaps(address) }) { return false }
            }
            return true
        }
    }

    package enum Path: Equatable, Sendable {
        case blocked
        // Only the external controller may attest a device, never a profile.
        case verifiedTunnel(String)
    }

    package static func rules(_ policy: VPNOnlyPolicy, path: Path = .blocked,
                              retaining previous: VPNOnlyPolicy? = nil, includeHome: Bool = false) throws -> String {
        let policies = [policy, previous].compactMap { $0 }
        var destinations = Set(policies.flatMap(\.addresses))
        if policies.contains(where: { !$0.domains.isEmpty }) {
            destinations.formUnion(VPNOnlyPolicy.pools)
        }
        return try render(destinations, path: path) + (includeHome ? render(Set(homePools), path: .blocked) : "")
    }

    /// Only the home pool may leave on the verified LAN. Road marks stay blocked everywhere.
    package static func home(_ policy: VPNOnlyPolicy, device: String, ipv6: Bool) throws -> String {
        guard !policy.domains.isEmpty, policy.addresses.isEmpty, device.hasPrefix("en"),
              let index = UInt32(device.dropFirst(2)), device == "en\(index)" else {
            throw VPNOnlyError.unsupported("home")
        }
        let road = try rules(policy)
        return road + homePools.map { cidr in
            let v6 = cidr.contains(":")
            let condition = v6 && !ipv6 ? "" : " on ! " + device
            return "block drop out quick\(condition) \(v6 ? "inet6" : "inet") from any to \(cidr)\n"
        }.joined()
    }

    static func render(_ destinations: Set<String>, path: Path) throws -> String {
        let condition: String
        switch path {
        case .blocked:
            condition = ""
        case .verifiedTunnel(let device):
            guard device.hasPrefix("utun"), let index = UInt32(device.dropFirst(4)),
                  device == "utun\(index)" else { throw VPNOnlyError.conflict(device) }
            condition = " on ! " + device
        }
        return destinations.sorted().map { cidr in
            let family = cidr.contains(":") ? "inet6" : "inet"
            return "block drop out quick\(condition) \(family) from any to \(cidr)\n"
        }.joined()
    }
}
#endif
