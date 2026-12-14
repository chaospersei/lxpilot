#if LXPILOT_PRIVATE
import Foundation
import Testing
@testable import LxPilotCore

@Suite struct VPNOnlyTests {
    var settings: AppSettings {
        var s = AppSettings()
        s.systemProxyEnabled = false
        s.tunEnabled = true
        s.autoSelector = false
        s.wifiMode = .routing
        return s
    }
    let proxy: JSON = ["type": "socks", "tag": "vpn", "server": "127.0.0.1", "server_port": 29572]
    let direct: JSON = ["type": "direct", "tag": "direct"]
    let profile: JSON = ["route": ["rules": [["outbound": "direct"]]]]
    func policy() throws -> VPNOnlyPolicy {
        try VPNOnlyPolicy(domains: ["private.lxp.test"], addresses: ["192.0.2.91", "2001:db8:1::/64"])
    }
    @Test func normalize() throws {
        let p = try VPNOnlyPolicy(domains: [" EXAMPLE.org. ", "a.example.org", "bücher.example"],
                                  addresses: ["192.0.2.45", "192.0.2.12/24", "2001:DB8::9/64"])
        #expect(p.domains == ["example.org", "xn--bcher-kva.example"])
        #expect(p.protects("a.b.example.org"))
        #expect(!p.protects("badexample.org"))
        #expect(p.addresses == ["192.0.2.0/24", "2001:db8::/64"])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try p.save(to: url)
        #expect(try VPNOnlyPolicy.load(from: url) == p)
        for bad in ["*.test", "https://host.test", "a..b", "127.0.0.1", "a.test/path", "-a.test", "a.test:53"] {
            #expect(throws: VPNOnlyError.self) { try VPNOnlyPolicy(domains: [bad]) }
        }
        for bad in ["0.0.0.0/0", "127.0.0.1", "198.18.0.0/15", "bad", "::/129"] {
            #expect(throws: VPNOnlyError.self) { try VPNOnlyPolicy(addresses: [bad]) }
        }
    }

    @Test func conflicts() throws {
        let version = try #require(CoreVersion("1.15.0-lx.1-rc.3"))
        let group: JSON = ["type": "selector", "tag": "top", "outbounds": ["nested"]]
        for choice in ["direct", "missing", "top"] {
            let nested: JSON = ["type": "urltest", "tag": "nested", "outbounds": ["vpn", choice]]
            #expect(throws: VPNOnlyError.self) {
                try ConfigBuilder.vpnOnly(["outbounds": [group, nested, proxy, direct]], settings: settings,
                                          policy: policy(), hostIPv6: true, version: version)
            }
        }
        let unsafe: [JSON] = [
            ["dns": ["servers": [["type": "udp", "server": "192.0.2.91"]]]],
            ["dns": ["servers": [["type": "fakeip"]]]],
            ["inbounds": [["type": "direct", "listen_port": 19573] as JSON]],
            ["outbounds": [["type": "socks", "tag": "vpn", "server": "192.0.2.91"]]],
            ["outbounds": [["type": "socks", "tag": "vpn", "server": "node.private.lxp.test"]]],
            ["inbounds": [["type": "tun", "tag": "t", "auto_route": true, "address": ["172.19.0.1/30"],
                           "route_exclude_address": ["192.0.2.0/24"]] as JSON]]
        ]
        for value in unsafe {
            #expect(throws: VPNOnlyError.self) {
                try ConfigBuilder.vpnOnly(value, settings: settings, policy: policy(), hostIPv6: false, version: version)
            }
        }
    }

    @Test func isolatedPolicy() throws {
        let version = try #require(CoreVersion("1.15.0-lx.1-rc.3"))
        let input: JSON = ["outbounds": [proxy, direct]]
        let empty = try VPNOnlyPolicy()
        let stable = settings
        let normal = ConfigBuilder.overlay(input, settings: stable, version: version)
        let unchanged = try ConfigBuilder.vpnOnly(input, settings: stable, policy: empty, hostIPv6: true, version: version)
        #expect(NSDictionary(dictionary: normal).isEqual(to: unchanged))
        let ip = try VPNOnlyPolicy(addresses: ["192.0.2.10"])
        let config = try ConfigBuilder.vpnOnly(input, settings: settings, policy: ip, hostIPv6: true, version: version)
        #expect(config["dns"] == nil)
        #expect((config["inbounds"] as? [JSON])?.count == 1)
        var unmanaged = settings
        unmanaged.manageInbounds = false
        #expect(throws: VPNOnlyError.self) {
            try ConfigBuilder.vpnOnly(input, settings: unmanaged, policy: ip, hostIPv6: true, version: version)
        }
    }

    #if os(macOS)
    @Test(arguments: ["114", "115"])
    func generate(_ line: String) throws {
        let env = ProcessInfo.processInfo.environment
        let binary = env["LXPILOT_TEST_CORE_" + line]
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        func run(_ args: [String]) throws -> String {
            let task = Process(), pipe = Pipe()
            task.executableURL = URL(fileURLWithPath: try #require(binary))
            task.arguments = args
            task.currentDirectoryURL = folder
            task.standardOutput = pipe
            task.standardError = pipe
            try task.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            task.waitUntilExit()
            #expect(task.terminationStatus == 0, "\(output)")
            return output
        }
        let text = try binary == nil ? (line == "114" ? "1.14.8-lx.52" : "1.15.0-lx.1-rc.3") : run(["version"])
        let version = try #require(CoreVersion(text))
        let template = ConfigBuilder.template(nodes: [proxy], testURL: "https://example.org/")
        for single in [try VPNOnlyPolicy(domains: ["private.lxp.test"]), try VPNOnlyPolicy(addresses: ["192.0.2.91"])] {
            var config = try ConfigBuilder.vpnOnly(template, settings: settings, policy: single, hostIPv6: true, version: version)
            let rules = try #require((config["route"] as? JSON)?["rules"] as? [JSON])
            #expect(rules.contains { $0["outbound"] as? String == "proxy" })
            if binary != nil {
                var experimental = try #require(config["experimental"] as? JSON)
                var cache = try #require(experimental["cache_file"] as? JSON)
                cache["path"] = "cache.db"
                experimental["cache_file"] = cache
                config["experimental"] = experimental
                try ConfigBuilder.serialize(config).write(to: folder.appendingPathComponent("config.json"))
                _ = try run(["check", "-c", "config.json"])
            }
        }
        for ipv6 in [true, false] {
            for available in [true, false] {
                var input = profile
                input["outbounds"] = available ? [proxy, direct] : [direct]
                var config = try ConfigBuilder.vpnOnly(input, settings: settings, policy: policy(),
                                                       hostIPv6: ipv6, version: version)
                #expect(input["inbounds"] == nil)
                let tun = try #require((config["inbounds"] as? [JSON])?.first)
                #expect((tun["route_address"] as? [String])?.count == (ipv6 ? 4 : 2))
                #expect(tun["dns_mode"] as? String == "disabled")
                #expect((tun["stack"] == nil) == (line == "115"))
                let rules = try #require((config["route"] as? JSON)?["rules"] as? [JSON])
                #expect(rules.first?["action"] as? String == "hijack-dns")
                #expect(rules[1]["domain_suffix"] as? [String] == ["private.lxp.test"])
                #expect(rules[1][available ? "outbound" : "action"] as? String == (available ? "vpn" : "reject"))
                #expect(!rules.contains { $0["outbound"] as? String == "direct" })
                var cache = try #require((config["experimental"] as? JSON)?["cache_file"] as? JSON)
                #expect(cache["store_fakeip"] as? Bool == true)
                cache["path"] = "cache.db"
                config["experimental"] = ["cache_file": cache]
                let data = try ConfigBuilder.serialize(config)
                if binary != nil {
                    try data.write(to: folder.appendingPathComponent("config.json"))
                    _ = try run(["check", "-c", "config.json"])
                }
                if ipv6 && available, let export = env["LXPILOT_GUARD_FIXTURES"] {
                    try data.write(to: URL(fileURLWithPath: export).appendingPathComponent("guard-\(line).json"))
                }
            }
        }
    }
    #endif
}
#endif
