#if LXPILOT_PRIVATE
import Foundation
import Testing
@testable import LxPilotCore

@Suite struct VPNOnlyImportTests {
    private func payload(_ domains: [String], _ addresses: [String]) throws -> String {
        let config: JSON = ["api_version": 1, "available": false, "tun_running": false, "fakeip": true,
                            "dns_managed": true, "revision": "1234567890abcdef", "domains": domains, "addresses": addresses]
        return String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self) + "\n"
    }

    private func importList(data: String, local: VPNOnlyPolicy) throws -> VPNOnlyImport {
        try VPNOnlyImport(snapshot: VPNOnlyHome.Snapshot(Data(data.utf8)), local: local)
    }

    @Test func mergeDraft() throws {
        let local = try VPNOnlyPolicy(domains: ["old.example.org", "keep.test"], addresses: ["192.0.2.1", "203.0.113.1"])
        let line = try payload(["EXAMPLE.org.", "child.keep.test"], ["192.0.2.0/24", "2001:db8::1"])
        let plan = try importList(data: line, local: local)
        #expect(plan.additions == ["example.org", "192.0.2.0/24", "2001:db8::1/128"])
        #expect(plan.merged.protects("old.example.org"))
        #expect(plan.merged.domains.contains("keep.test"))
        #expect(plan.merged.addresses.contains("203.0.113.1/32"))
        #expect(try importList(data: line, local: plan.merged).additions.isEmpty)
    }

    @Test func firstImport() throws {
        let empty = try VPNOnlyPolicy()
        let plan = try importList(data: payload(["example.org"], []), local: empty)
        #expect(plan.incoming == plan.merged)
        #expect(try importList(data: payload([], []), local: plan.merged).merged == plan.merged)
    }

    @Test func privateFileOnReplacement() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let initial = try VPNOnlyPolicy(domains: ["local.test"])
        try initial.save(to: file)
        let plan = try importList(data: payload(["remote.test"], []), local: initial)
        #expect(try VPNOnlyPolicy.load(from: file) == initial)
        try plan.merged.save(to: file)
        #expect(try VPNOnlyPolicy.load(from: file) == plan.merged)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
    }

    @Test func rejectEntireSnapshot() throws {
        let local = try VPNOnlyPolicy()
        let good = try payload(["example.org"], [])
        for bad in [String(good.dropFirst()), good + "extra", good.replacingOccurrences(of: "1234567890abcdef", with: ""),
                    try payload(["example.org", "*.test"], []), try payload([], ["127.0.0.1"]),
                    try payload(Array(repeating: "example.org", count: 257), [])] {
            #expect(throws: VPNOnlyHome.Status.self) { try importList(data: bad, local: local) }
        }
    }
}
#endif
