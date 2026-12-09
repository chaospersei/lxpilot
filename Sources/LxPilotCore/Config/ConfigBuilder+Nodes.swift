import Foundation

// MARK: - Node selector

extension ConfigBuilder {
    package static let nodeSelectorTag = "proxy"
    package static let nodeSelectorFallbackTag = "lxpilot-proxy"

    /// A profile that is just a list of nodes gets a `selector` over all of them, placed first, so
    /// the "Прокси" page has something to show and switch. `route.final` that pointed at a node is
    /// redirected to the selector with that node as `default`, so nothing changes until the user
    /// picks another one; rules that name a node directly keep it.
    package static func withNodeSelector(_ config: JSON) -> JSON {
        var outbounds = config["outbounds"] as? [JSON] ?? []
        let groupTypes: Set<String> = ["selector", "urltest"]
        guard !outbounds.contains(where: { groupTypes.contains(($0["type"] as? String) ?? "") }) else { return config }
        let everything = outboundsAndEndpoints(config)
        let nodes = everything.compactMap { outbound -> String? in
            guard !utilityTypes.contains((outbound["type"] as? String) ?? "") else { return nil }
            return outbound["tag"] as? String
        }
        guard !nodes.isEmpty else { return config }

        let tags = Set(everything.compactMap { $0["tag"] as? String })
        let tag = tags.contains(nodeSelectorTag) ? nodeSelectorFallbackTag : nodeSelectorTag
        guard !tags.contains(tag) else { return config }

        var config = config
        var route = config["route"] as? JSON ?? [:]
        let final = route["final"] as? String
        var selector: JSON = ["type": "selector", "tag": tag, "outbounds": nodes, "interrupt_exist_connections": false]
        if let final, nodes.contains(final) {
            selector["default"] = final
            route["final"] = tag
        } else if final == nil {
            route["final"] = tag   // sing-box would otherwise take the first outbound, which is now the selector anyway
        }
        outbounds.insert(selector, at: 0)
        config["outbounds"] = outbounds
        config["route"] = route
        return config
    }
}

// MARK: - Node description

extension ConfigBuilder {
    /// What the UI says about an outbound or endpoint: protocol, transport, TLS, server.
    package static func nodeInfo(_ config: JSON, tag: String, fallbackType: String? = nil) -> CurrentNode {
        let outbound = outboundsAndEndpoints(config).first { ($0["tag"] as? String) == tag }
        let tls = outbound?["tls"] as? JSON
        // Endpoints (WireGuard) keep the address in their first peer.
        let peer = (outbound?["peers"] as? [JSON])?.first
        return CurrentNode(
            tag: tag,
            type: outbound?["type"] as? String ?? fallbackType ?? "?",
            transport: (outbound?["transport"] as? JSON)?["type"] as? String,
            tls: tls?["enabled"] as? Bool ?? false,
            reality: ((tls?["reality"] as? JSON)?["enabled"] as? Bool) ?? false,
            server: (outbound?["server"] as? String) ?? (peer?["address"] as? String),
            port: ((outbound?["server_port"] as? NSNumber) ?? (peer?["port"] as? NSNumber))?.intValue)
    }

    /// Follows the proxy tag down through groups using `next` (the core's `now`, or the config's
    /// `default`/first member when the core is not running) until it reaches a node.
    package static func resolveExit(_ config: JSON, next: (String) -> String?) -> String? {
        guard var tag = proxyOutboundTag(config) else { return nil }
        var hops = 0
        while hops < 8, let following = next(tag), !following.isEmpty, following != tag {
            tag = following
            hops += 1
        }
        return tag
    }

    /// The node a fresh start would use, without the core: groups resolve by `default`, else first member.
    package static func plannedExit(_ config: JSON) -> String? {
        let all = outboundsAndEndpoints(config)
        return resolveExit(config) { tag in
            guard let group = all.first(where: { ($0["tag"] as? String) == tag }),
                  ["selector", "urltest"].contains((group["type"] as? String) ?? "") else { return nil }
            return (group["default"] as? String) ?? (group["outbounds"] as? [String])?.first
        }
    }

    /// The mode of every `urltest` group of a config, by tag. `least_test` and `round_robin` are
    /// the names the core used before 1.14.4-lx.40 and still loads.
    package static func groupModes(_ config: JSON?) -> [String: GroupMode] {
        guard let config else { return [:] }
        var modes: [String: GroupMode] = [:]
        for outbound in config["outbounds"] as? [JSON] ?? [] {
            guard (outbound["type"] as? String) == "urltest", let tag = outbound["tag"] as? String else { continue }
            switch (outbound["mode"] as? String ?? "").lowercased() {
            case "failover": modes[tag] = .failover
            case "balancer", "round_robin": modes[tag] = .balancer
            default: modes[tag] = (outbound["tolerance"] as? Bool) == false ? .hold : .fastest
            }
        }
        return modes
    }
}
