#if LXPILOT_PRIVATE
import Foundation
import Testing
@testable import LxPilotCore

@Suite struct VPNOnlyHandoffTests {
    private let revision = "0123456789abcdef"
    private let suffix = "example.org"

    @Test func access() throws {
        let token = String(repeating: "b2", count: 32)
        let pin = String(repeating: "AB", count: 32)
        let auth = try #require(VPNOnlyHomeAccess(gateway: "10.0.0.1", port: "8443", fingerprint: pin, token: token))
        let encoded = try JSONEncoder().encode(auth)
        let copied = try JSONDecoder().decode(VPNOnlyHomeAccess.self, from: encoded)
        #expect(copied.router?.fingerprint == pin.lowercased())
        #expect(copied.router?.url.path == "/api/lxpilot/guard")
        #expect(VPNOnlyHomeAccess(gateway: "10.0.0.1", port: "8443", fingerprint: pin, token: "") == nil)
        #expect(VPNOnlyHomeAccess(gateway: "8.8.8.8", port: "8443", fingerprint: pin, token: token) == nil)
    }

    @Test func savedAccess() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let file = root.appendingPathComponent("lxwrt-access.json")
        #expect(try VPNOnlyHomeAccess.load(from: file) == nil)
        let fingerprint = Array(repeating: "AB", count: 32).joined(separator: ":")
        for value in ["ad", "be"] {
            let access = try #require(VPNOnlyHomeAccess(gateway: "10.0.0.1", port: "8443",
                fingerprint: fingerprint, token: String(repeating: value, count: 32)))
            try access.save(to: file)
            #expect(try VPNOnlyHomeAccess.load(from: file) == access)
            #expect(try manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
            #expect(try manager.contentsOfDirectory(atPath: root.path) == [file.lastPathComponent])
        }
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(throws: Error.self) { try VPNOnlyHomeAccess.load(from: file) }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        for invalid in ["{}", String(repeating: "x", count: 4097),
                        #"{"gateway":"10.0.0.2","port":"8443","fingerprint":"bad","token":"invalid"}"#] {
            try Data(invalid.utf8).write(to: file)
            #expect(throws: Error.self) { try VPNOnlyHomeAccess.load(from: file) }
        }
        let link = root.appendingPathComponent("link")
        try manager.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(throws: POSIXError.self) { try VPNOnlyHomeAccess.load(from: link) }
        try VPNOnlyHomeAccess.forget(at: link)
        #expect(manager.fileExists(atPath: file.path))
        try VPNOnlyHomeAccess.forget(at: file)
        try VPNOnlyHomeAccess.forget(at: file)
        #expect(try VPNOnlyHomeAccess.load(from: file) == nil)
    }

    @Test func accessAcrossForms() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? VPNOnlyHomeAccess.forget(at: file) }
        var editor = LxWrtAccess(file: file)
        editor.restore()
        #expect(!editor.canForget && editor.port == "8443")
        editor.gateway = "10.1.1.1"
        editor.port = "9443"
        editor.fingerprint = String(repeating: "AB", count: 32)
        editor.token = String(repeating: "42", count: 32)
        editor.remember()
        #expect(editor.isSaved && editor.error == nil)
        for field in [\LxWrtAccess.gateway, \.port, \.fingerprint] {
            var next = LxWrtAccess(file: file)
            next.restore()
            #expect(next.isSaved && next.sessionAccess == editor.sessionAccess)
            next[keyPath: field] += "1"
            #expect(next.token.isEmpty && next.sessionAccess == nil)
            next.restore()
            #expect(next.token.isEmpty)
            next.remember()
            #expect(try VPNOnlyHomeAccess.load(from: file) == editor.sessionAccess)
        }
        editor.token = String(repeating: "af", count: 32)
        #expect(!editor.isSaved)
        editor.remember()
        var next = LxWrtAccess(file: file)
        next.restore()
        #expect(next.sessionAccess == editor.sessionAccess && next.isSaved)
        next.forget()
        #expect(!next.canForget && next.token.isEmpty && next.gateway.isEmpty && next.fingerprint.isEmpty)
        #expect(try VPNOnlyHomeAccess.load(from: file) == nil)
    }

    @Test func admission() throws {
        let policy = try VPNOnlyPolicy(domains: ["api." + suffix])
        var report: JSON = ["api_version": 1, "available": true, "revision": revision, "interface": "tun0",
                            "tun_running": true, "fakeip": true, "dns_managed": true, "domains": [suffix],
                            "addresses": ["192.0.2.1/32"]]
        func read(_ changes: JSON = [:]) throws -> VPNOnlyHome.Snapshot {
            let data = try ConfigBuilder.serialize(report.merging(changes) { _, rhs in rhs })
            return try VPNOnlyHome.Snapshot(data)
        }
        let legacy = try read()
        #expect(legacy.assess(policy) == .matches(revision))
        #expect(legacy.homeRevision(for: policy) == nil)
        report["dns_access"] = true
        #expect(try read().homeRevision(for: policy) == revision)
        for key in ["available", "fakeip", "dns_managed", "tun_running", "dns_access"] {
            #expect(try read([key: false]).homeRevision(for: policy) == nil)
        }
        #expect(try read(["warning": "unhealthy"]).homeRevision(for: policy) == nil)
        #expect(try read(["domains": ["elsewhere.test"]]).homeRevision(for: policy) == nil)
        let mixed = try VPNOnlyPolicy(domains: [suffix], addresses: ["192.0.2.1"])
        #expect(try read().homeRevision(for: mixed) == nil)
    }

    @Test func twoPools() throws {
        let policy = try VPNOnlyPolicy(domains: [suffix])
        let node: JSON = ["type": "socks", "tag": "vpn", "server": "127.0.0.1", "server_port": 29572]
        let version = try #require(CoreVersion("1.15.0-lx.1-rc.3"))
        func plan(_ policy: VPNOnlyPolicy) throws -> VPNOnlySession {
            try VPNOnlySession(profile: ["outbounds": [node]], policy: policy, version: version,
                               dnsPort: 29573, ipv6: true, autoHome: true)
        }
        let files = try plan(policy).files
        #expect(files["home.json"] == nil)
        let closed = try VPNOnlyPF.rules(policy, includeHome: true)
        #expect(files["closed"] == Data(closed.utf8))
        for key in ["closed", "home", "home4", "open"] {
            let rules = String(decoding: try #require(files[key]), as: UTF8.self)
                .replacingOccurrences(of: "utun4294967295", with: "utun17")
                .replacingOccurrences(of: "en4294967295", with: "en0")
            let lines = rules.split(separator: "\n")
            #expect(lines.count == 4)
            for cidr in VPNOnlyPF.homePools + VPNOnlyPolicy.pools {
                let line = try #require(lines.first { $0.hasSuffix("to " + cidr) })
                #expect(line.hasPrefix("block drop out quick"))
                let lan = VPNOnlyPF.homePools.contains(cidr)
                let home = key == "home" || (key == "home4" && !cidr.contains(":"))
                #expect(line.contains("on ! en0") == (home && lan))
                #expect(line.contains("on ! utun17") == (key == "open" && !lan))
            }
            #if os(macOS)
            if ProcessInfo.processInfo.environment["LXPILOT_PF_PARSE"] == "1" {
                let task = Process(), pipe = Pipe()
                task.executableURL = URL(fileURLWithPath: "/sbin/pfctl")
                task.arguments = ["-n", "-o", "none", "-f", "-"]
                task.standardInput = pipe
                try task.run()
                try pipe.fileHandleForWriting.write(contentsOf: Data(rules.utf8))
                try pipe.fileHandleForWriting.close()
                task.waitUntilExit()
                #expect(task.terminationStatus == 0)
            }
            #endif
        }
        let mixed = try VPNOnlyPolicy(domains: [suffix], addresses: ["192.0.2.1"])
        #expect(throws: VPNOnlyError.self) { try plan(mixed) }
        for invalid in ["utun1", "en", "en00", "en1\npass all"] {
            #expect(throws: VPNOnlyError.self) { try VPNOnlyPF.home(policy, device: invalid, ipv6: true) }
        }
    }
}
#endif
