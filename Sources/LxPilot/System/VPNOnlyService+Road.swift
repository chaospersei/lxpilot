#if LXPILOT_PRIVATE
import Foundation
import LxPilotCore

extension VPNOnlyService {
    /// Only read public session metadata, never the controller's credentials.
    static var observation: VPNOnlyRoad.Session? {
        guard exists else { return nil }
        let id = read("nonce") ?? ""
        let automatic = read("auto-home") == "1"
        let phase = VPNOnlyRoad.Session.Phase(rawValue: read("state") ?? "") ?? .unknown
        let date = try? FileManager.default.attributesOfItem(atPath: root + "/state")[.modificationDate] as? Date
        let fresh = date.map { (0..<8).contains(-$0.timeIntervalSinceNow) } ?? false
        let consistent = ConfigBuilder.validSessionID(id) && fresh && read("nonce") == id
        return .init(id: id, phase: consistent ? phase : .unknown, automatic: automatic)
    }

    private static func published(_ session: VPNOnlyRoad.Session) -> Bool {
        if session.automatic {
            guard let marker = read("ready"), marker.hasPrefix("road ") else { return false }
            return ConfigBuilder.validSessionID(String(marker.dropFirst(5)))
        }
        // The standalone controller publishes an empty root-only marker.
        let attrs = try? FileManager.default.attributesOfItem(atPath: root + "/ready")
        return attrs?[.type] as? FileAttributeType == .typeRegular && attrs?[.size] as? Int == 0
    }

    static func roadInputs(_ id: String) throws -> (policy: VPNOnlyPolicy, port: Int) {
        let prefix = "nameserver 127.0.0.1\nport "
        guard ConfigBuilder.validSessionID(id), let status = observation, status.road, status.id == id,
              published(status),
              let policy = try? VPNOnlyPolicy.load(from: URL(fileURLWithPath: root + "/policy.json")),
              !policy.isEmpty, let resolver = read(policy.domains.isEmpty ? "resolver" : "resolver-" + id),
              resolver.hasPrefix(prefix), let port = Int(resolver.dropFirst(prefix.count)),
              observation == status else { throw VPNOnlyError.unsupported("road unavailable") }
        return (policy, port)
    }

    static func checkRoad(_ id: String) async throws {
        guard let device = read("device"), device.hasPrefix("utun"),
              UInt32(device.dropFirst(4)) != nil else { throw VPNOnlyError.unsupported("road unavailable") }
        let policy = try roadInputs(id).policy
        let target: String
        if !policy.domains.isEmpty {
            target = "198.19.0.2"
        } else if let address = policy.addresses.first(where: { !$0.contains(":") }) ?? policy.addresses.first {
            target = String(address.prefix { $0 != "/" })
        } else { throw VPNOnlyError.unsupported("road unavailable") }
        let family = target.contains(":") ? ["-inet6"] : []
        let result = await Shell.run("/sbin/route", ["-n", "get"] + family + [target])
        guard result.ok, result.stdout.split(separator: "\n").contains(where: {
            $0.split(whereSeparator: \.isWhitespace) == ["interface:", Substring(device)]
        }), let status = observation, status.id == id, status.road, read("device") == device,
            published(status) else { throw VPNOnlyError.unsupported("road unavailable") }
    }
}
#endif
