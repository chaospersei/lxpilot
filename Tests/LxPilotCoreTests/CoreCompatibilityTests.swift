import Foundation
import Testing
@testable import LxPilotCore

@Suite struct CoreCompatibilityTests {
    @Test(arguments: ["1.14.8-lx.52", "1.14.8-lx.53", "1.14.9-lx.54", "1.15.0-lx.1-rc.3", "1.17.0-lx.1", "unknown"])
    func daemonAndTun(_ text: String) throws {
        let version = CoreVersion(text)
        var settings = AppSettings()
        settings.tunEnabled = true
        settings.tunStack = "system"
        let daemon = ConfigBuilder.daemonConfig(settings: settings, version: version)
        let flat = text == "1.14.8-lx.52" || text == "unknown"
        #expect((daemon["api"] == nil) == flat)
        let api = try #require(flat ? daemon : daemon["api"] as? JSON)
        #expect(api["listen"] as? String == "127.0.0.1:\(settings.lxdPort)")
        #expect(api["tls"] as? Bool == false)
        #expect(api["secret"] as? String == settings.lxdSecret)

        let modern = text.hasPrefix("1.15.") || text.hasPrefix("1.17.")
        let original: JSON = ["type": "tun", "stack": "mixed", "mtu": 1350]
        let profile: JSON = ["inbounds": [original]]
        func tun(_ config: JSON) -> JSON? {
            (config["inbounds"] as? [JSON])?.first { $0["type"] as? String == "tun" }
        }
        let generated = tun(ConfigBuilder.overlay([:], settings: settings, version: version))
        #expect(generated?["stack"] as? String == (modern ? nil : "system"))
        let managed = tun(ConfigBuilder.overlay(profile, settings: settings, version: version))
        #expect(managed?["stack"] as? String == (modern ? nil : "mixed"))
        #expect(managed?["mtu"] as? Int == 1350)
        settings.manageInbounds = false
        let unmanaged = tun(ConfigBuilder.overlay(profile, settings: settings, version: version))
        #expect(unmanaged?["stack"] as? String == "mixed")
    }

    @Test func channelIsPersistentAndDoesNotRestartTheCore() throws {
        var settings = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(settings.coreChannel == .stable)
        let key = settings.runtimeKey
        settings.coreChannel = .candidate
        #expect(settings.runtimeKey == key)
        let saved = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(AppSettings.self, from: saved).coreChannel == .candidate)
    }

    @Test func candidateRequiresMatchingArchiveAndChecksums() throws {
        func release(_ tag: String, draft: Bool = false, pre: Bool = true, sums: Bool = true, arch: String = "arm64") -> JSON {
            let names = ["sing-box-\(tag)-darwin-\(arch).tar.gz"] + (sums ? ["SHA256SUMS"] : [])
            return ["tag_name": tag, "prerelease": pre, "draft": draft,
                    "assets": names.map { ["name": $0, "browser_download_url": "https://example.org/" + $0] }]
        }
        let releases = [release("v1.15.0-lx.1-rc.3"), release("v1.15.0-lx.1-rc.10"),
                        release("v1.16.0-lx.1-rc.1", draft: true), release("v1.16.0-lx.2-rc.1", sums: false),
                        release("v1.17.0-lx.2-rc.1", arch: "amd64"), release("v1.18.0-lx.1", pre: false),
                        release("v1.19.0-lx.1-rc.1-test")]
        let data = try JSONSerialization.data(withJSONObject: releases)
        let list = try JSONDecoder().decode([CoreRelease].self, from: data)
        #expect(CoreRelease.candidate(in: list, architecture: "arm64")?.tag_name == "v1.15.0-lx.1-rc.10")
        #expect(CoreRelease.candidate(in: list, architecture: "amd64")?.tag_name == "v1.17.0-lx.2-rc.1")
        #expect(CoreRelease.candidate(in: [], architecture: "arm64") == nil)
    }

    private let nodes = """
    [
      {"type":"openconnect","server":"https://192.0.2.1","username":"demo","password":"demo"},
      {"type":"openvpn-client","tag":"vpn","server":"192.0.2.1","server_port":443,
       "tls":{"peer_fingerprint":["\(String(repeating: "aa", count: 32))"]},"username":"demo","password":"demo"},
      {"type":"masque-client","tag":"mc","server":"192.0.2.1","server_port":443,"tls":{"enabled":true,"server_name":"example.org"}},
      {"type":"trusttunnel","tag":"tt","server":"192.0.2.1","server_port":443,"username":"demo","password":"demo",
       "tls":{"enabled":true,"server_name":"example.org"}}
    ]
    """

    private func importNodes(_ text: String) throws -> JSON {
        let result = try ProfileImporter.convert(text, testURL: "https://example.org/")
        return try #require(ConfigBuilder.parseJSON(String(decoding: result.config, as: UTF8.self)))
    }

    @Test func nodeImport() throws {
        let config = try importNodes(nodes)
        #expect(ConfigBuilder.nodeCount(config) == 4)
        let endpoints = try #require(config["endpoints"] as? [JSON])
        #expect(endpoints.compactMap { $0["tag"] as? String } == ["openconnect-1", "vpn", "mc"])
        let outbounds = try #require(config["outbounds"] as? [JSON])
        #expect(outbounds.last?["type"] as? String == "trusttunnel")
        #expect(outbounds.first?["outbounds"] as? [String] == ["auto", "openconnect-1", "vpn", "mc", "tt"])
        let single = try importNodes(#"{"type":"masque-client","tag":"mc","server":"example.org"}"#)
        #expect(ConfigBuilder.nodeInfo(single, tag: "mc").protocolText == "MASQUE Client")
        for text in [#"{"type":"openconnect","tag":"proxy"}"#, #"{"type":"unknown"}"#,
                     #"[{"type":"masque","tag":"x"},{"type":"openconnect","tag":"x"}]"#] {
            #expect(throws: AppError.self) { try importNodes(text) }
        }
    }

    #if os(macOS)
    // Optional real binaries, supplied by the caller. Only check generated files, never start TUN.
    @Test(arguments: ["1.14", "1.15"])
    func checkWithBinary(_ line: String) throws {
        guard let binary = ProcessInfo.processInfo.environment["LXPILOT_TEST_CORE_" + line.replacingOccurrences(of: ".", with: "")] else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func run(_ args: [String]) throws -> String {
            let task = Process(), pipe = Pipe()
            task.executableURL = URL(fileURLWithPath: binary)
            task.currentDirectoryURL = dir
            task.arguments = args
            task.standardOutput = pipe
            task.standardError = pipe
            try task.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            task.waitUntilExit()
            #expect(task.terminationStatus == 0, "\(output)")
            return output
        }
        let version = try #require(CoreVersion(run(["version"])))
        #expect(version.base.prefix(2).map(String.init).joined(separator: ".") == line)
        var profiles = [try importNodes("vless://\(UUID().uuidString)@192.0.2.1:443?security=tls&sni=example.org&type=xhttp#demo")]
        if line == "1.15" { profiles.append(try importNodes(nodes)) }
        for profile in profiles {
            var settings = AppSettings()
            settings.wifiMode = .routing
            for tun in [true, false] {
                settings.tunEnabled = tun
                var config = ConfigBuilder.overlay(profile, settings: settings, version: version)
                var experimental = try #require(config["experimental"] as? JSON)
                experimental["cache_file"] = ["enabled": true, "path": dir.appendingPathComponent("cache.db").path] as JSON
                config["experimental"] = experimental
                try ConfigBuilder.serialize(config).write(to: dir.appendingPathComponent("config.json"))
                let output = try run(["check", "-c", "config.json"])
                #expect(!output.contains("deprecated"), "\(output)")
            }
        }
    }
    #endif
}
