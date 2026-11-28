import Foundation
import Testing
@testable import LxPilotCore

/// A profile shaped like a real one: a node, a direct outbound, service rules first.
private func profile(extraRules: [JSON] = [], ruleSets: [JSON] = [], inbounds: [JSON] = []) -> JSON {
    let node: JSON = ["type": "vless", "tag": "node-1", "server": "example.org", "server_port": 443, "uuid": "11111111-2222-3333-4444-555555555555"]
    let direct: JSON = ["type": "direct", "tag": "direct-out"]
    let sniff: JSON = ["action": "sniff"]
    let hijack: JSON = ["protocol": "dns", "action": "hijack-dns"]
    let privateRule: JSON = ["ip_is_private": true, "outbound": "direct-out"]
    let route: JSON = ["rules": [sniff, hijack, privateRule] + extraRules, "final": "node-1", "rule_set": ruleSets]
    let local: JSON = ["type": "local", "tag": "dns-local"]
    let dns: JSON = ["servers": [local]]
    return ["outbounds": [node, direct], "route": route, "dns": dns, "inbounds": inbounds]
}

private func settings(_ change: (inout AppSettings) -> Void = { _ in }) -> AppSettings {
    var value = AppSettings()
    value.clashPort = 19090
    value.clashSecret = "test-secret"
    value.mixedPort = 7890
    change(&value)
    return value
}

private func rules(_ config: JSON) -> [JSON] { (config["route"] as? JSON)?["rules"] as? [JSON] ?? [] }
private func inbounds(_ config: JSON, _ type: String) -> [JSON] {
    (config["inbounds"] as? [JSON] ?? []).filter { $0["type"] as? String == type }
}
private func index(_ rules: [JSON], where test: (JSON) -> Bool) -> Int? { rules.firstIndex(where: test) }

@Suite struct OverlayTests {
    @Test func clashAPIIsLoopbackWithOurSecret() throws {
        let config = ConfigBuilder.overlay(profile(), settings: settings())
        let clash = try #require((config["experimental"] as? JSON)?["clash_api"] as? JSON)
        #expect(clash["external_controller"] as? String == "127.0.0.1:19090")
        #expect(clash["secret"] as? String == "test-secret")
        #expect(clash["external_ui"] == nil)
    }

    /// A root core and a user core must not share a cache file: the root-owned one is not writable by the user.
    @Test func cacheFileDependsOnPrivilege() throws {
        func cachePath(_ tun: Bool) throws -> String {
            let config = ConfigBuilder.overlay(profile(), settings: settings { $0.tunEnabled = tun })
            return try #require(((config["experimental"] as? JSON)?["cache_file"] as? JSON)?["path"] as? String)
        }
        #expect(try cachePath(false).hasSuffix("cache-user.db"))
        #expect(try cachePath(true).hasSuffix("cache-root.db"))
    }

    @Test func managedInboundsReplaceTheProfileOnes() throws {
        let stale: JSON = ["type": "socks", "tag": "old", "listen_port": 1080]
        let config = ConfigBuilder.overlay(profile(inbounds: [stale]), settings: settings())
        #expect(inbounds(config, "socks").isEmpty)
        #expect(inbounds(config, "tun").isEmpty)
        let mixed = try #require(inbounds(config, "mixed").first)
        #expect(mixed["listen_port"] as? Int == 7890)
        #expect(mixed["listen"] as? String == "127.0.0.1")
    }

    @Test func profileInboundsAreKeptWhenNotManaged() {
        let own: JSON = ["type": "socks", "tag": "old", "listen_port": 1080]
        let config = ConfigBuilder.overlay(profile(inbounds: [own]), settings: settings { $0.manageInbounds = false })
        #expect(inbounds(config, "socks").count == 1)
        #expect(inbounds(config, "mixed").isEmpty)
    }

    /// A profile that is a bare list of nodes still gets a group to switch on the Proxies page,
    /// and nothing changes until the user picks another node.
    @Test func selectorIsAddedForAProfileWithoutGroups() throws {
        let config = ConfigBuilder.overlay(profile(), settings: settings())
        let first = try #require((config["outbounds"] as? [JSON])?.first)
        #expect(first["type"] as? String == "selector")
        #expect(first["tag"] as? String == "proxy")
        #expect(first["outbounds"] as? [String] == ["node-1"])
        #expect(first["default"] as? String == "node-1")
        #expect((config["route"] as? JSON)?["final"] as? String == "proxy")

        let off = ConfigBuilder.overlay(profile(), settings: settings { $0.autoSelector = false })
        #expect(((off["outbounds"] as? [JSON])?.first)?["type"] as? String == "vless")
    }
}

@Suite struct TunTests {
    /// An IPv6 address on the TUN makes macOS send IPv6 into the tunnel; a direct outbound cannot
    /// carry it when the Mac has no IPv6 of its own.
    @Test func tunGetsIPv6OnlyWhenTheHostHasIt() throws {
        let on = settings { $0.tunEnabled = true }
        let with = try #require(inbounds(ConfigBuilder.overlay(profile(), settings: on, hostIPv6: true), "tun").first)
        let without = try #require(inbounds(ConfigBuilder.overlay(profile(), settings: on, hostIPv6: false), "tun").first)
        #expect((with["address"] as? [String])?.contains { $0.contains(":") } == true)
        #expect((without["address"] as? [String])?.contains { $0.contains(":") } == false)
        #expect((without["address"] as? [String])?.isEmpty == false)
        #expect(with["auto_route"] as? Bool == true)

        #expect(ConfigBuilder.tunHasIPv6(ConfigBuilder.overlay(profile(), settings: on, hostIPv6: true)) == true)
        #expect(ConfigBuilder.tunHasIPv6(ConfigBuilder.overlay(profile(), settings: on, hostIPv6: false)) == false)
        #expect(ConfigBuilder.tunHasIPv6(ConfigBuilder.overlay(profile(), settings: settings())) == nil)
    }

    @Test func profileTunWinsButLosesIPv6WithTheHost() throws {
        let own: JSON = ["type": "tun", "tag": "my-tun", "address": ["10.10.0.1/30", "fd00::1/126"], "mtu": 1400]
        let config = ConfigBuilder.overlay(profile(inbounds: [own]), settings: settings { $0.tunEnabled = true }, hostIPv6: false)
        let tun = try #require(inbounds(config, "tun").first)
        #expect(tun["tag"] as? String == "my-tun")
        #expect(tun["mtu"] as? Int == 1400)
        #expect(tun["address"] as? [String] == ["10.10.0.1/30"])
    }

    @Test func exclusionsAreAddedToWhatTheProfileExcludes() throws {
        let geo: JSON = ["tag": "geoip-ru", "type": "remote", "format": "binary", "url": "https://example.org/geoip-ru.srs"]
        let own: JSON = ["type": "tun", "tag": "my-tun", "address": ["10.10.0.1/30"], "route_exclude_address": "100.64.0.0/10"]
        let chosen = settings {
            $0.tunEnabled = true
            $0.routing.tunExclude = TunExclusions(ruleSets: ["geoip-ru", "no-such-set"], addresses: ["8.8.8.8", "10.0.0.0/8", "not an address", "2001:db8::/32"])
        }
        func tun(_ hostIPv6: Bool) throws -> JSON {
            try #require(inbounds(ConfigBuilder.overlay(profile(ruleSets: [geo], inbounds: [own]), settings: chosen, hostIPv6: hostIPv6), "tun").first)
        }
        // A tag the config does not define would stop the core since 1.14.4-lx.37.
        #expect(try tun(false)["route_exclude_address_set"] as? [String] == ["geoip-ru"])
        #expect(try tun(false)["route_exclude_address"] as? [String] == ["100.64.0.0/10", "8.8.8.8/32", "10.0.0.0/8"])
        #expect(try tun(true)["route_exclude_address"] as? [String] == ["100.64.0.0/10", "8.8.8.8/32", "10.0.0.0/8", "2001:db8::/32"])
    }

    @Test func nothingIsWrittenWithoutExclusions() throws {
        let tun = try #require(inbounds(ConfigBuilder.overlay(profile(), settings: settings { $0.tunEnabled = true }), "tun").first)
        #expect(tun["route_exclude_address"] == nil)
        #expect(tun["route_exclude_address_set"] == nil)
    }

    @Test(arguments: [
        ("10.0.0.0/8", "10.0.0.0/8"), ("8.8.8.8", "8.8.8.8/32"), (" 1.2.3.4/32 ", "1.2.3.4/32"),
        ("2001:db8::1", "2001:db8::1/128"), ("fd00::/8", "fd00::/8"), ("0.0.0.0/0", "0.0.0.0/0"),
    ])
    func addressesAndSubnets(_ input: String, _ expected: String) {
        #expect(ConfigBuilder.normalizedCIDR(input) == expected)
    }

    @Test(arguments: ["", "example.org", "1.2.3", "1.2.3.4/33", "1.2.3.4/", "10.0.0.0/08", "1.2.3.4/8/8", "2001:db8::/129", "/24"])
    func notAnAddress(_ input: String) {
        #expect(ConfigBuilder.normalizedCIDR(input) == nil)
    }
}

@Suite struct RoutingOverlayTests {
    static let wifiMode = ConfigBuilder.wifiDirectMode

    /// Our rules go after the service rules (sniff, hijack-dns) and before the profile's first routing rule.
    @Test func appRulesAreInsertedAheadOfProfileRules() throws {
        let app = AppRule(name: "Firefox", path: "/Applications/Firefox.app", mode: .direct)
        let tool = AppRule(name: "curl", path: "/usr/bin/curl", mode: .proxy)
        let all = rules(ConfigBuilder.overlay(profile(), settings: settings { $0.appRules = [app, tool] }))
        func matches(_ rule: JSON, _ path: String) -> Bool {
            guard let pattern = (rule["process_path_regex"] as? [String])?.first,
                  let regex = try? NSRegularExpression(pattern: pattern) else { return false }
            return regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
        }
        // A bundle matches every process inside it; a bare executable matches only itself.
        // The path is a literal: its dot must not stand for any character.
        let direct = try #require(index(all) { matches($0, "/Applications/Firefox.app/Contents/MacOS/firefox") })
        let proxied = try #require(index(all) { matches($0, "/usr/bin/curl") })
        #expect(!matches(all[direct], "/Applications/FirefoxXapp/Contents/MacOS/firefox"))
        #expect(!matches(all[direct], "/Applications/Firefox.app"))
        #expect(!matches(all[proxied], "/usr/bin/curl-config"))
        #expect(all[direct]["outbound"] as? String == "direct-out")
        #expect(all[proxied]["outbound"] as? String == "proxy")   // the selector the overlay added
        let hijack = try #require(index(all) { $0["action"] as? String == "hijack-dns" })
        let profileRule = try #require(index(all) { $0["ip_is_private"] as? Bool == true })
        #expect(hijack < min(direct, proxied))
        #expect(max(direct, proxied) < profileRule)
    }

    @Test func disabledAppRulesLeaveNoTrace() {
        var rule = AppRule(name: "Firefox", path: "/Applications/Firefox.app", mode: .direct)
        rule.enabled = false
        let all = rules(ConfigBuilder.overlay(profile(), settings: settings { $0.appRules = [rule] }))
        #expect(!all.contains { $0["process_path_regex"] != nil })
    }

    @Test func commonRulesAndScenarios() throws {
        var routing = RoutingConfig()
        routing.scenarios[0].rules = [
            RouteRule(match: .domainSuffix, values: ["example.org", " "], target: .direct),
            RouteRule(match: .port, values: ["443", "abc"], target: .block),
            RouteRule(match: .ruleSet, values: ["no-such-set"], target: .proxy),   // unknown reference: dropped, not fatal
        ]
        routing.scenarios.append(RouteScenario(name: "Работа", rules: [RouteRule(match: .domainKeyword, values: ["corp"], target: .direct)], fallback: .proxy))
        let all = rules(ConfigBuilder.overlay(profile(), settings: settings { $0.routing = routing }))

        let suffix = try #require(all.first { ($0["domain_suffix"] as? [String]) == ["example.org"] })
        #expect(suffix["outbound"] as? String == "direct-out")
        #expect(suffix["clash_mode"] == nil)
        let port = try #require(all.first { $0["port"] != nil })
        #expect(port["port"] as? [Int] == [443])
        #expect(port["action"] as? String == "reject")
        #expect(!all.contains { ($0["rule_set"] as? [String]) == ["no-such-set"] })

        let scoped = try #require(all.first { ($0["domain_keyword"] as? [String]) == ["corp"] })
        #expect(scoped["clash_mode"] as? String == "Работа")
        // The scenario ends with a rule that takes everything else in that mode.
        let closing = try #require(all.last { $0["clash_mode"] as? String == "Работа" })
        #expect(closing["domain_keyword"] == nil)
        #expect(closing["outbound"] as? String == "proxy")
    }

    /// The routing mode of the Wi-Fi rules: a clash mode that sends everything out directly,
    /// placed above every other rule of ours, with DNS answered by the local resolver.
    @Test func wifiDirectModeSitsAboveEverythingElse() throws {
        let app = AppRule(name: "Firefox", path: "/Applications/Firefox.app", mode: .proxy)
        let config = ConfigBuilder.overlay(profile(), settings: settings { $0.wifiMode = .routing; $0.appRules = [app] })
        let all = rules(config)
        let direct = try #require(index(all) { $0["clash_mode"] as? String == Self.wifiMode })
        #expect(all[direct]["outbound"] as? String == "direct-out")
        let appRule = try #require(index(all) { $0["process_path_regex"] != nil })
        #expect(direct < appRule)
        let dnsRule = try #require(((config["dns"] as? JSON)?["rules"] as? [JSON])?.first)
        #expect(dnsRule["clash_mode"] as? String == Self.wifiMode)
        #expect(dnsRule["server"] as? String == "dns-local")

        let power = ConfigBuilder.overlay(profile(), settings: settings { $0.wifiMode = .power })
        #expect(!rules(power).contains { $0["clash_mode"] as? String == Self.wifiMode })
    }

    /// When the profile hijacks DNS only after its first routing rule, our block gets its own copy
    /// in front: otherwise DNS queries would be routed by our rules as ordinary traffic.
    @Test func lateServiceRulesAreCopiedAheadOfOurBlock() throws {
        let early: JSON = ["domain_suffix": ["early.example.org"], "outbound": "direct-out"]
        let hijack: JSON = ["protocol": "dns", "action": "hijack-dns"]
        var config = profile()
        var route = try #require(config["route"] as? JSON)
        route["rules"] = [early, hijack]
        config["route"] = route
        let app = AppRule(name: "Firefox", path: "/Applications/Firefox.app", mode: .direct)
        let all = rules(ConfigBuilder.overlay(config, settings: settings { $0.appRules = [app] }))
        let ours = try #require(index(all) { $0["process_path_regex"] != nil })
        let firstHijack = try #require(index(all) { $0["action"] as? String == "hijack-dns" })
        #expect(firstHijack < ours)
        #expect(all.filter { $0["action"] as? String == "hijack-dns" }.count == 2)
    }

    @Test func overlayedConfigSerialises() throws {
        let config = ConfigBuilder.overlay(profile(), settings: settings { $0.tunEnabled = true; $0.wifiMode = .routing })
        let data = try ConfigBuilder.serialize(config)
        #expect(ConfigBuilder.parseJSON(String(decoding: data, as: UTF8.self)) != nil)
    }
}

@Suite struct ProfileRulesTests {
    @Test func insertionPointIsTheFirstRoutingRule() {
        let sniff: JSON = ["action": "sniff"]
        let hijack: JSON = ["protocol": "dns", "action": "hijack-dns"]
        let route: JSON = ["domain": ["example.org"], "outbound": "direct-out"]
        let reject: JSON = ["domain": ["ads.example.org"], "action": "reject"]
        #expect(ConfigBuilder.insertionIndex([sniff, hijack, route, reject]) == 2)
        #expect(ConfigBuilder.insertionIndex([sniff, reject]) == 1)
        #expect(ConfigBuilder.insertionIndex([sniff, hijack]) == 2)
        #expect(ConfigBuilder.insertionIndex([]) == 0)
    }

    @Test func onlySingleConditionRulesConvert() throws {
        let direct: Set<String> = ["direct-out"]
        let simple: JSON = ["domain_suffix": ["example.org"], "outbound": "direct-out"]
        guard case .rule(let rule, let mode)? = ConfigBuilder.convert(simple, proxyTag: "proxy", directTags: direct) else {
            Issue.record("a single-condition rule must convert")
            return
        }
        #expect(rule.match == .domainSuffix)
        #expect(rule.values == ["example.org"])
        #expect(rule.target == .direct)
        #expect(mode == nil)

        let toProxy: JSON = ["rule_set": "geo", "outbound": "proxy", "clash_mode": "Работа"]
        guard case .rule(let scoped, let scopedMode)? = ConfigBuilder.convert(toProxy, proxyTag: "proxy", directTags: direct) else {
            Issue.record("a rule with clash_mode must convert")
            return
        }
        #expect(scoped.target == .proxy)
        #expect(scopedMode == "Работа")

        let two: JSON = ["protocol": ["quic"], "rule_set": ["geo"], "outbound": "direct-out"]
        #expect(ConfigBuilder.convert(two, proxyTag: "proxy", directTags: direct) == nil)
        let privateRule: JSON = ["ip_is_private": true, "outbound": "direct-out"]
        #expect(ConfigBuilder.convert(privateRule, proxyTag: "proxy", directTags: direct) == nil)
        let logical: JSON = ["type": "logical", "mode": "or", "rules": [simple], "outbound": "direct-out"]
        #expect(ConfigBuilder.convert(logical, proxyTag: "proxy", directTags: direct) == nil)
    }

    @Test func templateFromLinksIsACompleteConfig() throws {
        let nodes = ShareLinks.parseAll("trojan://a@one.example.org:443#one\ntrojan://b@two.example.org:443#two")
        let config = ConfigBuilder.template(nodes: nodes, testURL: "https://example.org/generate_204")
        let outbounds = try #require(config["outbounds"] as? [JSON])
        let tags = outbounds.compactMap { $0["tag"] as? String }
        #expect(Set(["proxy", "auto", "direct", "one", "two"]).isSubset(of: Set(tags)))
        #expect((config["route"] as? JSON)?["final"] as? String == "proxy")
        #expect(ConfigBuilder.nodeCount(config) == 2)
    }

    /// WireGuard and Tailscale are endpoints in sing-box, not outbounds, yet groups address them by tag.
    @Test func wireGuardNodeGoesToEndpoints() throws {
        let converted = try ProfileImporter.convert(WireGuardConfTests.amnezia, testURL: "https://example.org/generate_204", name: "Дом")
        let config = try #require(ConfigBuilder.parseJSON(String(decoding: converted.config, as: UTF8.self)))
        #expect(converted.nodeCount == 1)
        #expect(((config["endpoints"] as? [JSON])?.first)?["tag"] as? String == "Дом")
        let selector = try #require((config["outbounds"] as? [JSON])?.first { $0["tag"] as? String == "proxy" })
        #expect((selector["outbounds"] as? [String])?.contains("Дом") == true)
        #expect(!(config["outbounds"] as? [JSON] ?? []).contains { $0["type"] as? String == "wireguard" })
    }

    @Test func unrecognisedTextIsRefused() {
        #expect(throws: AppError.self) { try ProfileImporter.convert("hello", testURL: "https://example.org") }
    }
}

@Suite struct ProfileSnapshotTests {
    static let stored: JSON = {
        let sniff: JSON = ["action": "sniff"]
        let direct: JSON = ["domain_suffix": ["example.org"], "outbound": "direct-out"]
        let logical: JSON = ["type": "logical", "mode": "or", "rules": [direct], "outbound": "direct-out"]
        let geo: JSON = ["tag": "geoip-ru", "type": "remote", "format": "binary", "url": "https://example.org/geoip-ru.srs"]
        let route: JSON = ["rules": [sniff, direct, logical], "final": "node-1", "rule_set": [geo]]
        let node: JSON = ["type": "vless", "tag": "node-1", "server": "example.org", "server_port": 443]
        let out: JSON = ["type": "direct", "tag": "direct-out"]
        return ["outbounds": [node, out], "route": route]
    }()

    @Test func rulesComeFromTheFileAsWritten() {
        let snapshot = ProfileSnapshot(stored: Self.stored, effective: nil)
        #expect(snapshot.rules.count == 3)
        #expect(snapshot.rules.map(\.role) == [.service, .route, .route])
        #expect(snapshot.rules[1].converted != nil)
        #expect(snapshot.rules[2].converted == nil)   // a logical rule is shown, not editable
        #expect(snapshot.insertionIndex == 1)
        #expect(snapshot.finalTag == "node-1")
        #expect(snapshot.ruleSetTags == ["geoip-ru"])
        #expect(snapshot.routableTags.contains("node-1"))
    }

    /// Connected, the pickers offer what the core really has — the selector the overlay added
    /// included — while the list of profile rules stays the file's own.
    @Test func pickersFollowTheRunningConfig() {
        var settings = AppSettings()
        settings.clashSecret = "s"
        settings.appRules = [AppRule(name: "Firefox", path: "/Applications/Firefox.app", mode: .direct)]
        let running = ConfigBuilder.overlay(Self.stored, settings: settings)
        let snapshot = ProfileSnapshot(stored: Self.stored, effective: running)
        #expect(snapshot.routableTags.contains("proxy"))
        #expect(!ProfileSnapshot(stored: Self.stored, effective: nil).routableTags.contains("proxy"))
        #expect(snapshot.rules.count == 3)            // our inserted app rule is not a profile rule
        #expect(snapshot.finalTag == "node-1")        // nor is the final the overlay redirected
    }

    @Test func noProfileIsEmpty() {
        #expect(ProfileSnapshot.empty.rules.isEmpty)
        #expect(ProfileSnapshot.empty.routableTags.isEmpty)
        #expect(ProfileSnapshot.empty.insertionIndex == 0)
        #expect(ProfileSnapshot(stored: nil, effective: nil) == .empty)
    }
}

@Suite struct TypedListsTests {
    @Test func listsSplitOnCommasSemicolonsAndNewlines() {
        #expect(listEntries(" a.example.org, b.example.org;c.example.org\n\n d ") == ["a.example.org", "b.example.org", "c.example.org", "d"])
        #expect(listEntries("My Home Network, other") == ["My Home Network", "other"])   // a space is part of an entry…
        #expect(listEntries("10.0.0.1 10.0.0.2", spacesSeparate: true) == ["10.0.0.1", "10.0.0.2"])   // …unless entries cannot contain one
        #expect(listEntries("  ,; ").isEmpty)
    }

    @Test func tunAddressesAreSortedIntoUsableAndNot() {
        let parsed = TunExclusions.parseAddresses("8.8.8.8, 10.0.0.0/8 8.8.8.8/32; example.org\n1.2.3.4/33")
        #expect(parsed.accepted == ["8.8.8.8/32", "10.0.0.0/8"])   // normalised, the repeat dropped
        #expect(parsed.rejected == ["example.org", "1.2.3.4/33"])
    }
}
