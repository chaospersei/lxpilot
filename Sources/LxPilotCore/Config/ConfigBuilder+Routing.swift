import Foundation

// MARK: - Per-app routing

extension ConfigBuilder {
    /// Tag of the outbound that stands for "the proxy": the profile's `route.final` when it is a real
    /// node or a group, otherwise the first selector, otherwise the first node.
    package static func proxyOutboundTag(_ config: JSON) -> String? {
        let outbounds = outboundsAndEndpoints(config)
        let nonProxy: Set<String> = ["direct", "block", "dns"]
        func type(of tag: String) -> String? {
            outbounds.first(where: { ($0["tag"] as? String) == tag })?["type"] as? String
        }
        if let final = (config["route"] as? JSON)?["final"] as? String, let t = type(of: final), !nonProxy.contains(t) {
            return final
        }
        if let selector = outbounds.first(where: { ($0["type"] as? String) == "selector" }) {
            return selector["tag"] as? String
        }
        return outbounds.first(where: { !nonProxy.contains(($0["type"] as? String) ?? "") })?["tag"] as? String
    }

    package static func processPattern(for rule: AppRule) -> String {
        let escaped = NSRegularExpression.escapedPattern(for: rule.path)
        return rule.isBundle ? "^\(escaped)/" : "^\(escaped)$"
    }

    /// Tag of the first `direct` outbound, adding one when the profile has none.
    package static func ensureDirectTag(_ config: inout JSON) -> String {
        var outbounds = config["outbounds"] as? [JSON] ?? []
        if let tag = outbounds.first(where: { ($0["type"] as? String) == "direct" })?["tag"] as? String { return tag }
        let direct: JSON = ["type": "direct", "tag": "direct"]
        outbounds.append(direct)
        config["outbounds"] = outbounds
        return "direct"
    }

    /// Inserts rules ahead of the first routing rule, after the leading `sniff` / `hijack-dns`
    /// actions, so DNS interception keeps working and the inserted rules win over the profile's own
    /// rules and over the Global/Direct clash modes. A profile may hijack DNS only after some routing
    /// rules; then a copy of that action goes in front, otherwise DNS of the matched traffic would
    /// follow the inserted route instead of the resolver.
    package static func insertRules(_ inserted: [JSON], into config: JSON) -> JSON {
        guard !inserted.isEmpty else { return config }
        var config = config
        var route = config["route"] as? JSON ?? [:]
        var routeRules = route["rules"] as? [JSON] ?? []
        var block = inserted

        let position = insertionIndex(routeRules)
        let hijacksLater = routeRules[position...].contains { ($0["action"] as? String) == "hijack-dns" }
        let hijacksEarlier = routeRules[..<position].contains { ($0["action"] as? String) == "hijack-dns" }
        if hijacksLater, !hijacksEarlier {
            let hijack: JSON = ["protocol": "dns", "action": "hijack-dns"]
            block.insert(hijack, at: 0)
        }
        // Same for sniffing: domain rules need the sniffed host for TUN traffic, so a profile that
        // sniffs only later gets its sniff rule repeated in front of the inserted block.
        let sniffEarlier = routeRules[..<position].contains { ($0["action"] as? String) == "sniff" }
        if !sniffEarlier, let sniff = routeRules[position...].first(where: { ($0["action"] as? String) == "sniff" }) {
            block.insert(sniff, at: 0)
        }
        routeRules.insert(contentsOf: block, at: position)
        route["rules"] = routeRules
        config["route"] = route
        return config
    }

    /// `process_path_regex` rules for the "Приложения" page, one per mode.
    package static func withAppRules(_ config: JSON, rules: [AppRule]) -> JSON {
        guard !rules.isEmpty else { return config }
        var config = config
        let proxyTag = proxyOutboundTag(config)
        let directTag = rules.contains(where: { $0.mode == .direct }) ? ensureDirectTag(&config) : nil

        var inserted: [JSON] = []
        for mode in AppRouteMode.allCases {
            let patterns = rules.filter { $0.mode == mode }.map(processPattern(for:))
            guard !patterns.isEmpty, let target = (mode == .proxy ? proxyTag : directTag) else { continue }
            let rule: JSON = ["process_path_regex": patterns, "outbound": target]
            inserted.append(rule)
        }
        return insertRules(inserted, into: config)
    }
}

// MARK: - Wi-Fi direct mode

extension ConfigBuilder {
    /// Clash mode that sends everything out directly; the Wi-Fi rules switch to it on a "direct" network.
    /// The name is part of the config and of what the core remembers, so it is the same in every
    /// language; `modeTitle` translates it for display.
    package static let wifiDirectMode = "Напрямую (Wi-Fi)"   // l10n: fixed
    package static let wifiLocalDNSTag = "lxpilot-dns-local"

    /// A clash mode is the one switch the core flips at once, without a reload. Its rule goes in
    /// last, so it lands ahead of the per-app rules: on a "direct" network nothing is proxied.
    /// DNS follows it to a local server, or TUN lookups would still travel through the proxy.
    package static func withWiFiDirectMode(_ config: JSON) -> JSON {
        var config = config
        let directTag = ensureDirectTag(&config)
        let rule: JSON = ["clash_mode": wifiDirectMode, "outbound": directTag]
        config = insertRules([rule], into: config)

        guard var dns = config["dns"] as? JSON, var servers = dns["servers"] as? [JSON], !servers.isEmpty else { return config }
        var localTag = servers.first(where: { ($0["type"] as? String) == "local" })?["tag"] as? String
        if localTag == nil {
            let local: JSON = ["type": "local", "tag": wifiLocalDNSTag]
            servers.append(local)
            dns["servers"] = servers
            localTag = wifiLocalDNSTag
        }
        guard let localTag else { return config }
        var dnsRules = dns["rules"] as? [JSON] ?? []
        let dnsRule: JSON = ["clash_mode": wifiDirectMode, "server": localTag]
        dnsRules.insert(dnsRule, at: 0)
        dns["rules"] = dnsRules
        config["dns"] = dns
        return config
    }
}

// MARK: - Routing scenarios

extension ConfigBuilder {
    /// Rule-set tags the profile defines itself.
    package static func profileRuleSetTags(_ config: JSON) -> [String] {
        ((config["route"] as? JSON)?["rule_set"] as? [JSON] ?? []).compactMap { $0["tag"] as? String }
    }

    /// Tags a rule may send traffic to: groups first, then nodes.
    package static func routableOutboundTags(_ config: JSON) -> [String] {
        let outbounds = outboundsAndEndpoints(config)
        let skip: Set<String> = ["direct", "block", "dns"]
        let groups = outbounds.filter { ["selector", "urltest"].contains(($0["type"] as? String) ?? "") }
        let nodes = outbounds.filter { !skip.contains(($0["type"] as? String) ?? "") && !["selector", "urltest"].contains(($0["type"] as? String) ?? "") }
        return (groups + nodes).compactMap { $0["tag"] as? String }
    }

    /// The rule as sing-box JSON, or nil when it has nothing usable (then it is skipped, not broken).
    package static func ruleJSON(_ rule: RouteRule, mode: String?, proxyTag: String?, directTag: String, knownRuleSets: Set<String>) -> JSON? {
        guard rule.enabled else { return nil }
        var values = rule.values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if rule.match == .ruleSet { values = values.filter { knownRuleSets.contains($0) } }
        guard !values.isEmpty else { return nil }

        var json: JSON = [:]
        if rule.match == .port {
            let ports = values.compactMap { Int($0) }.filter { (1...65535).contains($0) }
            guard !ports.isEmpty else { return nil }
            json[rule.match.key] = ports
        } else {
            json[rule.match.key] = values
        }
        if let mode { json["clash_mode"] = mode }
        switch rule.target {
        case .block: json["action"] = "reject"
        case .direct: json["outbound"] = directTag
        case .proxy:
            guard let proxyTag else { return nil }
            json["outbound"] = proxyTag
        case .outbound(let tag):
            json["outbound"] = tag
        }
        return json
    }

    /// Common rules (no mode) and one `clash_mode` block per enabled scenario, each closed by the
    /// scenario's fallback so the mode fully decides where the rest goes.
    package static func withRouting(_ config: JSON, routing: RoutingConfig) -> JSON {
        let active = routing.scenarios.filter { $0.enabled && ($0.isCommon ? !$0.rules.isEmpty : true) }
        guard !active.isEmpty else { return config }
        var config = config
        let proxyTag = proxyOutboundTag(config)
        let directTag = ensureDirectTag(&config)

        // Remote rule-sets from the editor, unless the profile already defines the tag.
        var route = config["route"] as? JSON ?? [:]
        var ruleSets = route["rule_set"] as? [JSON] ?? []
        var known = Set(profileRuleSetTags(config))
        for source in routing.ruleSets where source.enabled && !source.tag.isEmpty && !known.contains(source.tag) {
            guard URL(string: source.url)?.scheme != nil else { continue }
            let entry: JSON = [
                "tag": source.tag, "type": "remote", "format": source.format, "url": source.url,
                "download_detour": directTag, "update_interval": "24h",
            ]
            ruleSets.append(entry)
            known.insert(source.tag)
        }
        route["rule_set"] = ruleSets
        config["route"] = route

        var inserted: [JSON] = []
        for scenario in active {
            let mode: String? = scenario.isCommon ? nil : scenario.name.trimmingCharacters(in: .whitespaces)
            if let mode, mode.isEmpty { continue }
            for rule in scenario.rules {
                if let json = ruleJSON(rule, mode: mode, proxyTag: proxyTag, directTag: directTag, knownRuleSets: known) {
                    inserted.append(json)
                }
            }
            if let mode {
                var fallback: JSON = ["clash_mode": mode]
                switch scenario.fallback {
                case .block: fallback["action"] = "reject"
                case .direct: fallback["outbound"] = directTag
                case .proxy: fallback["outbound"] = proxyTag ?? directTag
                case .outbound(let tag): fallback["outbound"] = tag
                }
                inserted.append(fallback)
            }
        }
        return insertRules(inserted, into: config)
    }
}
