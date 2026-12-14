#if LXPILOT_PRIVATE
import Foundation
import Testing
@testable import LxPilotCore

@Suite struct VPNOnlySessionTests {
    private let proxy: JSON = ["type": "vless", "tag": "vpn", "server": "192.0.2.18", "server_port": 443,
                               "uuid": "11111111-1111-4111-8111-111111111111"]
    private let endpoint: JSON = ["type": "wireguard", "tag": "wg", "private_key": "must-not-be-exported"]

    private func session(_ profile: JSON, autoHome: Bool = false) throws -> VPNOnlySession {
        try VPNOnlySession(profile: profile, policy: VPNOnlyPolicy(domains: ["service.private.lxp.test"]),
                           version: #require(CoreVersion("1.15.0-lx.1-rc.3")), dnsPort: 29573,
                           ipv6: true, autoHome: autoHome)
    }

    @Test(arguments: [false, true])
    func mixedProfile(autoHome: Bool) throws {
        let unrelated: JSON = ["type": "selector", "tag": "other", "outbounds": ["wg"]]
        let profile: JSON = ["outbounds": [unrelated, proxy], "endpoints": [endpoint], "route": ["final": "vpn"]]
        let files = try session(profile, autoHome: autoHome).files
        #expect(!files.values.contains { String(decoding: $0, as: UTF8.self).contains("must-not-be-exported") })
        let data = try #require(files["config.json"])
        let config = try #require(ConfigBuilder.parseJSON(String(decoding: data, as: UTF8.self)))
        #expect(config["endpoints"] == nil)
        #expect((config["outbounds"] as? [JSON])?.compactMap { $0["tag"] as? String } == ["vpn"])
        let rules = try #require((config["route"] as? JSON)?["rules"] as? [JSON])
        #expect(rules.contains { $0["domain_suffix"] != nil && $0["outbound"] as? String == "vpn" })
        #expect(rules.last?["action"] as? String == "reject")
    }

    @Test func endpointDependencies() throws {
        let group: JSON = ["type": "selector", "tag": "group", "default": "vpn", "outbounds": ["vpn", "auto"]]
        let auto: JSON = ["type": "urltest", "tag": "auto", "outbounds": ["vpn", "wg"]]
        var chained = proxy
        chained["detour"] = "wg"
        let profiles: [JSON] = [
            ["endpoints": [endpoint]],
            ["outbounds": [proxy], "endpoints": [endpoint], "route": ["final": "wg"]],
            ["outbounds": [proxy, group, auto], "endpoints": [endpoint]],
            ["outbounds": [chained], "endpoints": [endpoint]]
        ]
        for profile in profiles {
            #expect(throws: VPNOnlyError.unsupported("endpoint")) { try session(profile) }
        }
        var duplicate = endpoint
        duplicate["tag"] = "vpn"
        #expect(throws: VPNOnlyError.self) { try session(["outbounds": [proxy], "endpoints": [duplicate]]) }
        #expect(throws: VPNOnlyError.self) { try session(["outbounds": [proxy], "endpoints": "bad"]) }
        #expect(throws: VPNOnlyError.self) { try session(["outbounds": [proxy], "route": ["final": "missing"]]) }
    }

    @Test func retainGroupAndDetour() throws {
        let group: JSON = ["type": "selector", "tag": "group", "outbounds": ["vpn"]]
        var chained = proxy
        chained["detour"] = "relay"
        let relay: JSON = ["type": "socks", "tag": "relay", "server": "192.0.2.19", "server_port": 1080]
        let data = try #require(session(["outbounds": [group, chained, relay], "endpoints": [endpoint]]).files["config.json"])
        let config = try #require(ConfigBuilder.parseJSON(String(decoding: data, as: UTF8.self)))
        #expect((config["outbounds"] as? [JSON])?.compactMap { $0["tag"] as? String } == ["group", "vpn", "relay"])
    }

    @Test func localizedErrors() {
        let errors: [VPNOnlyError] = [.invalidAddress("private-value"), .invalidDomain("private-value"),
                                      .conflict("private-value"), .unsupported("private-value"), .unsupported("endpoint")]
        for error in errors {
            let message = (error as Error).localizedDescription
            #expect(message == error.errorDescription)
            #expect(!message.contains("private-value"))
            #expect(!message.contains("VPNOnlyError"))
        }
        #expect(VPNOnlyError.unsupported("endpoint").localizedDescription.contains("WireGuard"))
    }

    @Test func privilegedInput() throws {
        let version = try #require(CoreVersion("1.15.0-lx.1-rc.3"))
        let node: JSON = ["type": "socks", "tag": "vpn", "server": "127.0.0.1", "server_port": 29572]
        let policy = try VPNOnlyPolicy(addresses: ["192.0.2.91"])
        func plan(_ profile: JSON, probe: Bool = false) throws -> VPNOnlySession {
            try VPNOnlySession(profile: profile, policy: policy, version: version,
                               dnsPort: 29573, ipv6: false, probe: probe)
        }
        let profile: JSON = ["outbounds": [node], "log": ["output": "/tmp/untrusted"],
                             "inbounds": [["type": "mixed", "listen": "0.0.0.0"]]]
        let files = try plan(profile).files
        #expect(files["domains"]?.isEmpty == true)
        let config = String(decoding: try #require(files["config.json"]), as: UTF8.self)
        #expect(!config.contains("untrusted") && !config.contains("mixed"))
        #expect(throws: VPNOnlyError.self) { try plan(profile, probe: true) }
        var unsafe = node
        unsafe["tls"] = ["key_path": "/tmp/input"]
        #expect(throws: VPNOnlyError.self) { try plan(["outbounds": [unsafe]]) }
        #expect(throws: VPNOnlyError.self) { try plan(["outbounds": [node], "services": [node]]) }
    }

    @Test func snapshot() throws {
        let version = try #require(CoreVersion("1.15.0-lx.1-rc.3"))
        let node: JSON = ["type": "socks", "tag": "vpn", "server": "127.0.0.1", "server_port": 29572]
        let policy = try VPNOnlyPolicy(domains: ["service.private.lxp.test"], addresses: ["192.0.2.91"])
        for probe in [true, false] {
            let session = try VPNOnlySession(profile: ["outbounds": [node]], policy: policy, version: version,
                                             dnsPort: 29573, ipv6: false, probe: probe)
            let data = try #require(session.files["config.json"])
            let config = try #require(ConfigBuilder.parseJSON(String(decoding: data, as: UTF8.self)))
            let tun = try #require((config["inbounds"] as? [JSON])?.first)
            #expect(tun["auto_route"] as? Bool == !probe)
            #expect((config["experimental"] as? JSON)?["clash_api"] == nil)
            let closed = String(decoding: try #require(session.files["closed"]), as: UTF8.self)
            #expect(closed.contains(probe ? "198.19.0.2/32" : "198.19.0.0/16"))
            #expect(!closed.contains("utun"))
            if let dir = ProcessInfo.processInfo.environment["LXPILOT_GUARD_FIXTURES"] {
                let folder = URL(fileURLWithPath: dir).appendingPathComponent(probe ? "probe" : "session")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                for (key, value) in session.files { try value.write(to: folder.appendingPathComponent(key)) }
            }
        }
    }
}
#endif
