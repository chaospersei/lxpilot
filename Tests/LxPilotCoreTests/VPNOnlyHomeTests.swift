#if LXPILOT_PRIVATE
import Foundation
import Testing
@testable import LxPilotCore

@Suite struct VPNOnlyHomeTests {
    let pin = String(repeating: "ab", count: 32)
    let revision = "0123456789abcdef"
    var policy: VPNOnlyPolicy {
        get throws { try VPNOnlyPolicy(domains: ["api.example.org"], addresses: ["192.0.2.0/25", "2001:db8:1::/64"]) }
    }
    func assess(_ changes: JSON = [:]) throws -> VPNOnlyHome.Status {

        var report: JSON = ["api_version": 1, "revision": revision, "available": true, "interface": "tun0", "tun_running": true,
                            "dns_managed": true, "fakeip": true, "domains": ["example.org"],
                            "addresses": ["192.0.2.0/24", "2001:db8::/32"]]
        report.merge(changes) { _, value in value }
        let data = try ConfigBuilder.serialize(report)
        do { return try VPNOnlyHome.Snapshot(data).assess(policy) }
        catch let status as VPNOnlyHome.Status { return status }
    }

    @Test func endpoint() {
        for ip in ["127.0.0.1", "192.168.1.1/path", "example.org", "10.0.0.1:80", "172.32.0.1", "1.1.1.1"] {
            #expect(VPNOnlyHome(gateway: ip, port: "443", fingerprint: pin) == nil)
        }
        #expect(VPNOnlyHome(gateway: "10.0.0.1", port: "0", fingerprint: pin) == nil)
        #expect(VPNOnlyHome(gateway: "10.0.0.1", port: "443", fingerprint: "ab") == nil)
        #expect(VPNOnlyHome(gateway: "172.16.0.1", port: "443", fingerprint: pin)?.url.absoluteString == "https://172.16.0.1:443/api/lxpilot/guard")
    }

    @Test func token() {
        #expect(VPNOnlyHome.validToken(pin))
        for bad in ["", pin.uppercased(), pin + "\r\n", String(pin.dropLast()), "Bearer " + pin] {
            #expect(!VPNOnlyHome.validToken(bad))
        }
    }

    @Test func coverage() throws {
        #expect(try assess() == .matches(revision))
        for name in ["x.api.example.org", "otherexample.org", "api.example.org.test"] {
            #expect(try assess(["domains": [name]]) == .missing("api.example.org"))
        }
        #expect(try assess(["addresses": ["192.0.2.4/32", "2001:db8::/32"]]) == .missing("192.0.2.0/25"))
        #expect(try assess(["addresses": ["192.0.2.0/24"]]) == .missing("2001:db8:1::/64"))
    }

    @Test func unavailable() throws {
        #expect(try assess(["api_version": 2]) == .unsupportedAPI)
        #expect(try assess(["api_version": NSNull()]) == .invalid)
        #expect(try assess(["revision": "", "addresses": [String](), "domains": [String]()]) == .inactive)
        #expect(try assess(["revision": ""]) == .invalid)
        #expect(try assess(["warning": "fw4"]) == .inactive)
        #expect(try assess(["tun_running": false]) == .inactive)
        #expect(try assess(["available": false]) == .inactive)
        #expect(try assess(["fakeip": false]) == .dnsMissing)
        #expect(try assess(["dns_managed": false]) == .dnsMissing)
        #expect(try assess(["domains": ["*.org"]]) == .invalid)
    }

    @Test func transition() throws {
        var monitor = VPNOnlyHome.Monitor()
        let wifi = try #require(VPNOnlyHome.Path(route: "gateway: 10.1.1.1\ninterface: en0"))
        let ethernet = try #require(VPNOnlyHome.Path(route: "gateway: 10.1.1.1\ninterface: en1"))
        #expect(VPNOnlyHome.Path(route: "gateway: 10.1.1.1\ninterface: utun7") == nil)
        let result = VPNOnlyHome.Status.matches(revision)
        #expect(monitor.record(result, before: wifi, after: wifi) == .verifying)
        #expect(monitor.record(result, before: wifi, after: wifi) == result)
        #expect(monitor.record(result, before: wifi, after: ethernet) == .away)
        #expect(monitor.record(result, before: ethernet, after: ethernet) == .verifying)
        #expect(monitor.record(.unreachable, before: ethernet, after: ethernet) == .unreachable)
        #expect(monitor.record(result, before: ethernet, after: ethernet) == .verifying)
        #expect(monitor.record(.matches("fedcba9876543210"), before: ethernet, after: ethernet) == .verifying)
        #expect(monitor.record(result, before: nil, after: nil) == .away)
    }
}
#endif
