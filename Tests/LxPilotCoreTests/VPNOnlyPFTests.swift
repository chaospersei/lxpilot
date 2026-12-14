#if LXPILOT_PRIVATE
import Foundation
import Testing
@testable import LxPilotCore

@Suite struct VPNOnlyPFTests {
    @Test func existingStates() throws {
        let policy = try VPNOnlyPolicy(domains: ["example.org"], addresses: ["192.0.2.0/24", "2001:db8:20::/64"])
        let check = try VPNOnlyPF.StateCheck(policy, includeHome: false)
        #expect(check.allows("all tcp 10.1.1.2:61820 -> 203.0.113.1:443 ESTABLISHED:ESTABLISHED"))
        #expect(check.allows("en0 udp fe80::1%en0[53] <- fe80::2%en0[61234] MULTIPLE:SINGLE"))
        #expect(!check.allows("all tcp 10.1.1.2:61000 -> 192.0.2.13:443 ESTABLISHED:ESTABLISHED"))
        #expect(!check.allows("all udp 198.19.0.2:443 <- 10.1.1.2:63130"))
        #expect(!check.allows("en0 tcp 10.1.1.2:60000 (192.0.2.3:12345) -> 203.0.113.1:80"))
        #expect(!check.allows("all udp [2001:db8:20::ff]:443 <- [2001:db8:1::1]:57000"))
        #expect(!check.allows("en0 udp fd7a:6c78:7069:1::f[443] <- fe80::1%en0[60000]"))
        #expect(!check.allows("not a recognized state"))
        #expect(!check.allows("en0 tcp 10.1.1.2:60000 -> ?"))
        #expect(!check.allows("en0 tcp 10.1.1.2:60000 (203.0.113.1:12345) -> ?"))
        #expect(!check.allows("en0 tcp 10.1.1.2:60000 -> 203.0.113.1:12345 (unknown)"))
        let home = try VPNOnlyPF.StateCheck(policy, includeHome: true)
        for line in ["all udp 10.1.1.2:51111 -> 198.18.1.1:443",
                     "all tcp 2001:2::1[443] <- 2001:db8::1[59000]"] {
            #expect(check.allows(line))
            #expect(!home.allows(line))
        }
    }

    @Test func selective() throws {
        let domains = try VPNOnlyPolicy(domains: ["example.org"])
        let ips = try VPNOnlyPolicy(addresses: ["192.0.2.90", "2001:db8:20::/64"])
        let empty = try VPNOnlyPolicy()
        #expect(try VPNOnlyPF.rules(empty).isEmpty)
        let closed = try VPNOnlyPF.rules(domains)
        #expect(closed.components(separatedBy: "block drop out quick").count == 3)
        #expect(!closed.contains("example.org"))
        for pool in VPNOnlyPolicy.pools { #expect(closed.contains("to " + pool)) }
        let narrowed = try VPNOnlyPF.rules(ips, path: .verifiedTunnel("utun17"))
        #expect(narrowed == "block drop out quick on ! utun17 inet from any to 192.0.2.90/32\n" +
            "block drop out quick on ! utun17 inet6 from any to 2001:db8:20::/64\n")
        let union = try VPNOnlyPF.rules(ips, retaining: domains)
        #expect(union.split(separator: "\n").count == 4)
        #expect(try VPNOnlyPF.rules(empty, retaining: domains) == closed)
        #expect(!union.contains("pass") && !union.contains("to any"))
    }

    @Test(arguments: ["", "en0", "utun", "utun-1", "utun0\npass all", "utun00", "utun4294967296"])
    func invalidDevice(_ value: String) throws {
        let policy = try VPNOnlyPolicy(domains: ["example.org"])
        #expect(throws: VPNOnlyError.self) {
            try VPNOnlyPF.rules(policy, path: .verifiedTunnel(value))
        }
    }

    #if os(macOS)
    @Test func parser() throws {
        guard ProcessInfo.processInfo.environment["LXPILOT_PF_PARSE"] == "1" else { return }
        let policy = try VPNOnlyPolicy(domains: ["example.org"], addresses: ["192.0.2.90", "2001:db8:20::/64"])
        for path in [VPNOnlyPF.Path.blocked, .verifiedTunnel("utun77")] {
            let input = Pipe(), log = Pipe(), task = Process()
            task.executableURL = URL(fileURLWithPath: "/sbin/pfctl")
            task.arguments = ["-n", "-v", "-o", "none", "-f", "-"]
            task.standardInput = input
            task.standardOutput = log
            task.standardError = log
            let rules = try VPNOnlyPF.rules(policy, path: path)
            try task.run()
            try input.fileHandleForWriting.write(contentsOf: Data(rules.utf8))
            try input.fileHandleForWriting.close()
            let output = String(decoding: log.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            task.waitUntilExit()
            #expect(task.terminationStatus == 0, "\(output)")
            #expect(output.components(separatedBy: "block drop out quick").count == 5, "\(output)")
        }
    }
    #endif
}
#endif
