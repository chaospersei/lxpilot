#if LXPILOT_PRIVATE
import Foundation
import Testing
@testable import LxPilotCore

@Suite struct VPNOnlyRoadTests {
    let session = "1234567890abcdef"
    func observation(_ phase: VPNOnlyRoad.Session.Phase, automatic: Bool = true) -> VPNOnlyRoad.Session {
        .init(id: session, phase: phase, automatic: automatic)
    }

    typealias Entry = VPNOnlyRoad.Entry
    func entry(_ lookup: WiFiLookup = .network("A"), action: WiFiAction? = .connect,
               mode: WiFiMode = .power, router: String? = "r1", automatic: Bool = true) -> Entry {
        var s = settings
        s.wifiDefault = action
        s.wifiMode = mode
        var tracker = WiFiTracker(router: router)
        _ = tracker.launchLookup(lookup)
        return Entry(tracker: tracker, settings: s, automatic: automatic)
    }

    @Test func homeRoadHomeWithoutSSID() {
        var road = VPNOnlyRoad()
        func step(_ phase: VPNOnlyRoad.Session.Phase, _ time: Double, running: Bool = false) -> VPNOnlyRoad.Command {
            road.update(observation(phase), entry: entry(.unknown), running: running, owner: running ? session : nil, now: time)
        }
        #expect(step(.active, 0) == .none)
        #expect(step(.active, 5) == .none)
        #expect(step(.switching, 6) == .none)
        #expect(step(.home, 7) == .none)
        #expect(step(.blocked, 18) == .none)
        #expect(step(.active, 20) == .start)
        #expect(step(.active, 22, running: true) == .none)
        road.recordManual(false, session: observation(.active), entry: entry(.unknown))
        #expect(step(.active, 30) == .none)
        #expect(step(.switching, 31, running: true) == .stop)
        #expect(step(.home, 33) == .none)
        #expect(step(.active, 45) == .start)
        #expect(step(.home, 46, running: true) == .stop)
    }

    @Test func trustedHomeIsNotAnSSID() throws {
        var s = settings
        var rule = WiFiRule(ssid: "Home", action: .disconnect)
        let oldData = try JSONEncoder().encode(rule)
        #expect(try JSONDecoder().decode(WiFiRule.self, from: oldData).lxWrtHome == nil)
        rule.lxWrtHome = true
        s.wifiRules = [rule, WiFiRule(ssid: "Off", action: .disconnect)]
        s.wifiDefault = .connect
        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        var tracker = WiFiTracker()
        _ = tracker.launchLookup(.network("Home"))
        #expect(Entry(tracker: tracker, settings: restored, automatic: true).action == .connect)
        #expect(Entry(tracker: tracker, settings: restored, automatic: false).action == .disconnect)
        _ = tracker.launchLookup(.network("Off"))
        #expect(Entry(tracker: tracker, settings: restored, automatic: true).action == .disconnect)
    }

    @Test func unchangedAndManualStartInDisconnectNetwork() {
        var road = VPNOnlyRoad()
        let current = observation(.active)
        let unchanged = entry(action: nil), off = entry(action: .disconnect)
        #expect(road.update(current, entry: unchanged, running: true, owner: session, now: 0) == .none)
        #expect(road.update(current, entry: off, running: true, owner: session, now: 1) == .stop)
        road.recordManual(true, session: current, entry: off)
        #expect(road.update(current, entry: off, running: true, owner: session, now: 2) == .none)
        #expect(road.update(current, entry: unchanged, running: true, owner: session, now: 3) == .none)
        #expect(road.update(observation(.home), entry: unchanged, running: true, owner: session, now: 4) == .stop)
    }

    @Test func newNetworkRearmsButGuardRestartDoesNot() {
        for (a, b) in [(entry(), entry(.network("B"))), (entry(.unknown), entry(.unknown, router: "r2"))] {
            var road = VPNOnlyRoad()
            let active = observation(.active)
            road.recordManual(false, session: active, entry: a)
            #expect(road.update(observation(.blocked), entry: a, running: false, owner: nil, now: 2) == .none)
            #expect(road.update(active, entry: a, running: false, owner: nil, now: 20) == .none)
            #expect(road.update(active, entry: b, running: false, owner: nil, now: 21) == .start)
            #expect(road.update(active, entry: b, running: true, owner: session, now: 22) == .none)
        }
    }

    @Test func routingDoesNotStopProfileAndManualSessionFollowsWiFi() {
        let sessionState = observation(.active, automatic: false)
        var road = VPNOnlyRoad()
        #expect(road.update(sessionState, entry: entry(), running: false, owner: nil, now: 0) == .start)
        let direct = entry(action: .disconnect, mode: .routing)
        #expect(road.update(sessionState, entry: direct, running: true, owner: session, now: 1) == .syncRouting)
        #expect(road.update(sessionState, entry: direct, running: true, owner: session, now: 2) == .none)
        #expect(road.update(sessionState, entry: entry(mode: .routing), running: true, owner: session, now: 3) == .syncRouting)
        #expect(road.update(nil, entry: entry(), running: true, owner: session, now: 4) == .stop)
        #expect(road.update(nil, entry: entry(), running: false, owner: nil, now: 5) == .start)
        #expect(road.update(nil, entry: entry(), running: true, owner: nil, now: 6) == .none)
    }

    @Test func noDefaultBeforeLookupOrOffWiFi() {
        var road = VPNOnlyRoad(), tracker = WiFiTracker()
        var s = settings
        s.wifiDefault = .connect
        _ = tracker.hint(router: "r2")
        let pending = Entry(tracker: tracker, settings: s, automatic: true)
        _ = road.update(observation(.home), entry: entry(), running: false, owner: nil, now: 0)
        for candidate in [pending, entry(.none), entry(action: .disconnect)] {
            #expect(road.update(observation(.active), entry: candidate, running: false, owner: nil, now: 10) == .none)
        }
        #expect(road.update(observation(.active), entry: entry(.unknown), running: false, owner: nil, now: 15) == .start)
    }

    @Test func cancelledStartAndSuspendedProfileRespectNoAction() {
        var road = VPNOnlyRoad()
        let current = observation(.active)
        let nothing = entry(action: nil)
        #expect(road.update(current, entry: entry(), running: false, owner: nil, now: 0) == .none)
        #expect(road.update(current, entry: nothing, running: false, owner: nil, now: 15) == .none)
        road.recordManual(true, session: current, entry: nothing)
        #expect(road.update(observation(.blocked), entry: nothing, running: true, owner: session, now: 20) == .stop)
        #expect(road.update(current, entry: entry(.network("B"), action: nil), running: false, owner: nil, now: 22) == .start)
    }

    @Test func transientFailureIsRetriedWithLimit() {
        var road = VPNOnlyRoad()
        func run(_ t: Double) -> VPNOnlyRoad.Command {
            road.update(observation(.active), entry: entry(), running: false, owner: nil, now: t)
        }
        #expect(run(0) == .none)
        #expect(run(8) == .start)
        #expect(run(9) == .none)
        #expect(run(13) == .start)
        #expect(run(27) == .none)
        #expect(run(28) == .start)
        #expect(run(200) == .none)
        for phase in [VPNOnlyRoad.Session.Phase.degraded, .unknown, .blocked] {
            #expect(road.update(observation(phase), entry: entry(), running: true, owner: session, now: 210) == .stop)
        }
        #expect(road.update(nil, entry: entry(), running: true, owner: nil, now: 212) == .none)
    }

    let proxy: JSON = ["type": "socks", "tag": "vpn", "server": "192.0.2.3", "server_port": 1080]
    var settings: AppSettings {
        var s = AppSettings()
        s.useSystemService = true
        s.serviceAddress = "localhost"
        s.serviceFingerprint = "fixture"
        s.tunEnabled = true
        s.systemProxyEnabled = false
        return s
    }

    @Test(arguments: [false, true])
    func normalProfileAlongsideGuard(ipv6: Bool) throws {
        let input: JSON = ["outbounds": [proxy, ["type":"direct", "tag":"plain"] as JSON],
                           "endpoints": [["type":"wireguard", "tag":"other"]],
                           "route": ["final":"vpn", "rules":[["domain_suffix":["example.test"],"outbound":"plain"] as JSON]] as JSON,
                           "dns": ["servers": [["type":"local","tag":"original"]]]]
        let policy = try VPNOnlyPolicy(domains: ["example.test"])
        let result = try ConfigBuilder.roadProfile(input, settings: settings, hostIPv6: ipv6, version: nil,
                                                  policy: policy, session: session, port: 52345)
        #expect(ConfigBuilder.roadOwner(result) == session)
        let inputs = try #require(result["inbounds"] as? [JSON])
        let tun = try #require(inputs.first { $0["type"] as? String == "tun" })
        let excluded = try #require(tun["route_exclude_address"] as? [String])
        for pool in VPNOnlyPolicy.pools + VPNOnlyPF.homePools {
            #expect(excluded.contains(pool) == (ipv6 || !pool.contains(":")))
        }
        let dns = try #require(result["dns"] as? JSON)
        let servers = try #require(dns["servers"] as? [JSON])
        #expect(servers.first?["tag"] as? String == "original")
        #expect(servers.last?["server_port"] as? Int == 52345)
        let route = try #require(result["route"] as? JSON)
        let rules = try #require(route["rules"] as? [JSON])
        #expect(rules.first?["action"] as? String == "reject")
        #expect(rules[1]["outbound"] as? String == "vpn")
        #expect(rules.last?["outbound"] as? String == "plain")
        #expect(route["final"] as? String == ConfigBuilder.nodeSelectorTag)
        #expect(result["endpoints"] != nil && input["inbounds"] == nil)
    }

    @Test(arguments: [false, true])
    func protectedRulesPrecedeWiFiDirect(ipOnly: Bool) throws {
        var s = settings
        s.wifiMode = .routing
        let input: JSON = [
            "outbounds": [proxy],
            "route": ["rules": [["action":"sniff"], ["protocol":"dns", "action":"hijack-dns"]]],
            "dns": ["servers": [["type":"local","tag":"original"]]]
        ]
        let policy = try VPNOnlyPolicy(domains: ipOnly ? [] : ["example.test"], addresses: ["192.0.2.90/31"])
        let result = try ConfigBuilder.roadProfile(input, settings: s, hostIPv6: false, version: nil,
                                                  policy: policy, session: session, port: 52345)
        #expect(ConfigBuilder.roadOwner(result) == session)
        let tun = try #require((result["inbounds"] as? [JSON])?.first { $0["type"] as? String == "tun" })
        #expect((tun["route_exclude_address"] as? [String])?.contains("192.0.2.90/31") == true)
        let dns = try #require(result["dns"] as? JSON)
        let names = try #require(dns["rules"] as? [JSON])
        #expect(names.last?["clash_mode"] as? String == ConfigBuilder.wifiDirectMode)
        if ipOnly {
            #expect(names.count == 1)
            #expect((dns["servers"] as? [JSON])?.last?["server_port"] == nil)
        } else {
            #expect(names.first?["domain_suffix"] as? [String] == policy.domains)
            #expect(names.first?["server"] as? String == "lxpilot-protected-" + session)
        }
        let route = try #require(result["route"] as? JSON)
        let rules = try #require(route["rules"] as? [JSON])
        let direct = try #require(rules.firstIndex { $0["clash_mode"] as? String == ConfigBuilder.wifiDirectMode })
        let first = rules[..<direct]
        #expect(first.first?["action"] as? String == "sniff")
        #expect(first.contains { $0["action"] as? String == "reject" })
        #expect(first.contains { $0["ip_cidr"] as? [String] == policy.addresses && $0["outbound"] as? String == "vpn" })
        if !ipOnly {
            #expect(first.contains { $0["domain_suffix"] as? [String] == policy.domains && $0["outbound"] as? String == "vpn" })
        }
    }

    @Test func refuseConflicts() throws {
        let policy = try VPNOnlyPolicy(domains: ["example.test"])
        func build(_ extra: JSON, _ s: AppSettings) throws -> JSON {
            var input = extra
            input["outbounds"] = [proxy]
            return try ConfigBuilder.roadProfile(input, settings: s, hostIPv6: false, version: nil,
                                                 policy: policy, session: session, port: 50001)
        }
        let tun: JSON = ["type":"tun","tag":"bad","address":["172.31.253.1/30"],"auto_route":true]
        #expect(throws: VPNOnlyError.self) { try build(["inbounds":[tun]], settings) }
        #expect(throws: VPNOnlyError.self) { try build(["dns":["servers":[["type":"fakeip"]]]], settings) }
        var unsafe = settings
        unsafe.systemProxyEnabled = true
        #expect(throws: VPNOnlyError.self) { try build([:], unsafe) }
    }
}
#endif
