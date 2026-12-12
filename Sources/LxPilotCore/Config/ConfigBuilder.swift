import Foundation

package enum ConfigBuilder {
    package static let utilityTypes: Set<String> = ["direct", "block", "dns", "selector", "urltest", "chain"]
    package static let endpointTypes: Set<String> = ["wireguard", "tailscale", "openvpn-client", "openconnect", "masque-client"]

    package static func daemonConfig(settings: AppSettings, version: CoreVersion?) -> JSON {
        let api: JSON = ["listen": "127.0.0.1:\(settings.lxdPort)", "tls": false, "secret": settings.lxdSecret]
        return version?.usesDaemonSections == true ? ["api": api] : api
    }

    package static func parseJSON(_ text: String) -> JSON? {
        guard let data = text.data(using: .utf8) else { return nil }
        // json5Allowed: sing-box configs are often written with comments and trailing commas.
        return (try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed])) as? JSON
    }

    package static func serialize(_ config: JSON) throws -> Data {
        try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// Everything a rule or a group may point at: `outbounds` plus `endpoints` (WireGuard / AmneziaWG /
    /// Tailscale live there since sing-box 1.11 but are addressed by tag like any outbound).
    package static func outboundsAndEndpoints(_ config: JSON) -> [JSON] {
        (config["outbounds"] as? [JSON] ?? []) + (config["endpoints"] as? [JSON] ?? [])
    }

    package static func nodeCount(_ config: JSON) -> Int {
        outboundsAndEndpoints(config).filter { !utilityTypes.contains(($0["type"] as? String) ?? "") }.count
    }

    /// Runtime overlay applied on top of the selected profile right before it goes to the core.
    /// `hostIPv6` — whether the Mac itself has working IPv6 (`hostHasGlobalIPv6`); it decides
    /// whether the TUN interface gets an IPv6 address.
    package static func overlay(_ profile: JSON, settings: AppSettings, hostIPv6: Bool = true, version: CoreVersion? = nil) -> JSON {
        var config = profile
        let root = settings.runsAsRoot

        var log = config["log"] as? JSON ?? [:]
        log["level"] = settings.logLevel
        config["log"] = log

        var experimental = config["experimental"] as? JSON ?? [:]
        var clash = experimental["clash_api"] as? JSON ?? [:]
        clash["external_controller"] = "127.0.0.1:\(settings.clashPort)"
        clash["secret"] = settings.clashSecret
        clash.removeValue(forKey: "external_ui")
        experimental["clash_api"] = clash
        var cache = experimental["cache_file"] as? JSON ?? [:]
        cache["enabled"] = true
        cache["path"] = Paths.cacheDB(root: root).path
        experimental["cache_file"] = cache
        config["experimental"] = experimental

        // Routing scenarios first, then app rules: each insertion lands ahead of the previous one,
        // so the forced per-app routes end up first and win over everything.
        if settings.autoSelector { config = withNodeSelector(config) }
        if settings.routing.replaceProfileRules { config = withoutConvertibleRules(config) }
        config = withRouting(config, routing: settings.routing)
        config = withAppRules(config, rules: settings.appRules.filter { $0.enabled })
        if settings.wifiMode == .routing { config = withWiFiDirectMode(config) }

        guard settings.manageInbounds else { return config }

        let existing = config["inbounds"] as? [JSON] ?? []
        let managed: Set<String> = ["tun", "mixed", "http", "socks"]
        var inbounds = existing.filter { !managed.contains(($0["type"] as? String) ?? "") }

        // Reuse the profile's own tags so route rules that match on `inbound` keep working.
        let ownMixed = existing.first(where: { ($0["type"] as? String) == "mixed" })
        let mixedTag = (ownMixed?["tag"] as? String) ?? "mixed-in"
        let mixed: JSON = [
            "type": "mixed",
            "tag": mixedTag,
            "listen": settings.allowLAN ? "::" : "127.0.0.1",
            "listen_port": settings.mixedPort,
        ]
        inbounds.append(mixed)

        if settings.tunEnabled {
            // The profile author's TUN settings win.
            var tun: JSON = existing.first(where: { ($0["type"] as? String) == "tun" }) ?? [
                "type": "tun",
                "tag": "tun-in",
                "address": ["172.19.0.1/30", "fdfe:dcba:9876::1/126"],
                "auto_route": true,
                "strict_route": true,
                "stack": settings.tunStack,
            ]
            // 1.15 selects sing-tun when stack is absent. Only change the managed runtime copy.
            if version?.usesNativeTun == true { tun.removeValue(forKey: "stack") }
            // An IPv6 address on the TUN makes macOS believe it has IPv6 and send such traffic into
            // the tunnel. The proxy carries it; a direct route cannot when the Mac has no IPv6 of
            // its own: the tunnel accepts the connection, the dial fails with "no route to host",
            // and the app, having connected, never falls back to IPv4. Without the address apps
            // see the Mac's real state and use IPv4 by themselves.
            if !hostIPv6, let addresses = tun["address"] as? [String] {
                let v4 = addresses.filter { !$0.contains(":") }
                if !v4.isEmpty { tun["address"] = v4 }
            }
            tun = withTunExclusions(tun, exclude: settings.routing.tunExclude,
                                    ruleSetTags: Set(profileRuleSetTags(config)), hostIPv6: hostIPv6)
            inbounds.append(tun)
            var route = config["route"] as? JSON ?? [:]
            route["auto_detect_interface"] = true
            config["route"] = route
        }
        config["inbounds"] = inbounds
        return config
    }

    /// Adds the user's exclusions to what the TUN inbound already excludes. The core turns the
    /// rule-sets into routes itself (on a command-line core `route_exclude_address_set` equals
    /// `route_exclude_address`) and keeps them current as the sets update. A tag the config does
    /// not define is left out: since 1.14.4-lx.37 an unknown reference stops the core.
    package static func withTunExclusions(_ tun: JSON, exclude: TunExclusions, ruleSetTags: Set<String>, hostIPv6: Bool) -> JSON {
        func list(_ value: Any?) -> [String] {
            if let many = value as? [String] { return many }
            if let one = value as? String { return [one] }
            return []
        }
        var tun = tun
        var addresses = list(tun["route_exclude_address"])
        for address in exclude.addresses.compactMap(normalizedCIDR) where !addresses.contains(address) {
            // A TUN without an IPv6 address has no IPv6 routes to cut holes in.
            if address.contains(":"), !hostIPv6 { continue }
            addresses.append(address)
        }
        if !addresses.isEmpty { tun["route_exclude_address"] = addresses }

        var sets = list(tun["route_exclude_address_set"])
        for tag in exclude.ruleSets where ruleSetTags.contains(tag) && !sets.contains(tag) { sets.append(tag) }
        if !sets.isEmpty { tun["route_exclude_address_set"] = sets }
        return tun
    }

    /// `10.0.0.0/8` as it is, a bare address as a /32 or /128 block; nil for anything else.
    package static func normalizedCIDR(_ text: String) -> String? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard (1...2).contains(parts.count), !parts[0].isEmpty else { return nil }
        var v4 = in_addr()
        var v6 = in6_addr()
        let bits: Int
        if inet_pton(AF_INET, parts[0], &v4) == 1 {
            bits = 32
        } else if inet_pton(AF_INET6, parts[0], &v6) == 1 {
            bits = 128
        } else {
            return nil
        }
        guard parts.count == 2 else { return "\(parts[0])/\(bits)" }
        guard let prefix = Int(parts[1]), (0...bits).contains(prefix), String(prefix) == parts[1] else { return nil }
        return "\(parts[0])/\(prefix)"
    }

    /// Whether the config's TUN interface has an IPv6 address; nil without a TUN inbound.
    package static func tunHasIPv6(_ config: JSON?) -> Bool? {
        guard let tun = (config?["inbounds"] as? [JSON])?.first(where: { ($0["type"] as? String) == "tun" }) else { return nil }
        if let addresses = tun["address"] as? [String] { return addresses.contains { $0.contains(":") } }
        return (tun["address"] as? String)?.contains(":") ?? false
    }
}

extension TunExclusions {
    /// What was typed into the addresses field, sorted into what the config can take (normalised,
    /// without repeats) and what is neither an address nor a subnet.
    package static func parseAddresses(_ text: String) -> (accepted: [String], rejected: [String]) {
        var accepted: [String] = []
        var rejected: [String] = []
        for entry in listEntries(text, spacesSeparate: true) {
            guard let value = ConfigBuilder.normalizedCIDR(entry) else {
                rejected.append(entry)
                continue
            }
            if !accepted.contains(value) { accepted.append(value) }
        }
        return (accepted, rejected)
    }
}
