#if LXPILOT_PRIVATE
import Foundation

extension ConfigBuilder {
    private static let companionDNS = "lxpilot-protected-"

    /// Identify a service core left behind by a crashed client. Never treat a normal
    /// service core as the companion of a different (or already removed) session.
    package static func roadOwner(_ config: JSON?) -> String? {
        guard let dns = config?["dns"] as? JSON, let servers = dns["servers"] as? [JSON],
              let last = servers.last,
              last["server"] as? String == "127.0.0.1" || last["type"] as? String == "local",
              let tag = last["tag"] as? String, tag.hasPrefix(companionDNS) else { return nil }
        let id = String(tag.dropFirst(companionDNS.count))
        return validSessionID(id) ? id : nil
    }

    package static func validSessionID(_ id: String) -> Bool {
        id.utf8.count == 16 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Preserve the normal profile, editor, selector and Clash API. The service TUN must
    /// never install routes to either FakeIP pool or the controller's TUN subnet.
    package static func roadProfile(_ profile: JSON, settings: AppSettings, hostIPv6: Bool,
                                    version: CoreVersion?, policy: VPNOnlyPolicy,
                                    session: String, port: Int) throws -> JSON {
        guard settings.tunEnabled, settings.manageInbounds, !settings.systemProxyEnabled,
              settings.useSystemService, settings.servicePaired, !policy.isEmpty, validSessionID(session),
              (49152...55999).contains(port) else { throw VPNOnlyError.unsupported("road profile") }
        var config = overlay(profile, settings: settings, hostIPv6: hostIPv6, version: version)
        var route = config["route"] as? JSON ?? [:]
        var dns = config["dns"] as? JSON ?? [:]
        var servers = dns["servers"] as? [JSON] ?? []
        let tag = companionDNS + session
        guard dns["fakeip"] == nil, !servers.contains(where: {
            $0["type"] as? String == "fakeip" || $0["tag"] as? String == tag
        }) else { throw VPNOnlyError.conflict("fakeip") }
        let pools = VPNOnlyPolicy.pools + VPNOnlyPF.homePools
        let excluded = pools + policy.addresses + [VPNOnlySession.tunnelAddress + "/30", "fd7a:6c78:7069:2::1/126"]
        let reserved = try excluded.map(GuardPrefix.init)
        guard let vpn = try safeVPN(profile, protected: reserved, policy: policy),
              var inputs = config["inbounds"] as? [JSON],
              let index = inputs.firstIndex(where: { $0["type"] as? String == "tun" }),
              inputs[index]["auto_route"] as? Bool == true,
              let addresses = inputs[index]["address"] as? [String], !addresses.isEmpty else {
            throw VPNOnlyError.unsupported("road profile")
        }
        for address in addresses {
            let net = try GuardPrefix(address)
            if reserved.contains(where: net.overlaps) { throw VPNOnlyError.conflict("TUN address") }
        }
        var exclusions = TunExclusions()
        exclusions.addresses = try excluded.map { try GuardPrefix($0).cidr }
        inputs[index] = withTunExclusions(inputs[index], exclude: exclusions, ruleSetTags: [], hostIPv6: hostIPv6)
        config["inbounds"] = inputs

        // DNS intercepted by the ordinary TUN must also reach the independent resolver.
        // Preserve the original implicit DNS default when adding our server.
        if servers.isEmpty { servers = [["type": "local", "tag": "lxpilot-local"]] }
        if servers.count == 1, route["default_domain_resolver"] == nil {
            route["default_domain_resolver"] = servers[0]["tag"] as? String ?? "0"
        }
        if policy.domains.isEmpty {
            // An IP-only session has no DNS listener. Keep the ownership marker
            // on an unreferenced local server, leaving the profile's default first.
            servers.append(["type": "local", "tag": tag])
        } else {
            servers.append(["type": "udp", "tag": tag, "server": "127.0.0.1", "server_port": port])
            let names: JSON = ["domain_suffix": policy.domains, "server": tag, "disable_cache": true]
            dns["rules"] = [names] + (dns["rules"] as? [JSON] ?? [])
        }
        dns["servers"] = servers
        config["dns"] = dns
        // Match sniffed names as well as mixed requests before any direct mode.
        // A virtual IP can only be decoded by its own tunnel.
        var protectedRules: [JSON] = [["ip_cidr": pools, "action": "reject"]]
        if !policy.domains.isEmpty { protectedRules.append(["domain_suffix": policy.domains, "outbound": vpn.root]) }
        if !policy.addresses.isEmpty { protectedRules.append(["ip_cidr": policy.addresses, "outbound": vpn.root]) }
        config["route"] = route
        return insertRules(protectedRules, into: config)
    }

    /// Dedicated split tunnel. The caller must install the independent guard before publishing DNS.
    package static func vpnOnly(_ profile: JSON, settings: AppSettings, policy: VPNOnlyPolicy,
                                hostIPv6: Bool, version: CoreVersion, dnsPort: Int = 19573) throws -> JSON {
        let config = overlay(profile, settings: settings, hostIPv6: hostIPv6, version: version)
        if policy.isEmpty { return config }
        guard settings.manageInbounds, settings.tunEnabled, !settings.systemProxyEnabled,
              let inputs = config["inbounds"] as? [JSON],
              var tun = inputs.first(where: { $0["type"] as? String == "tun" }),
              let tag = tun["tag"] as? String, !tag.isEmpty, tag != "guard-dns",
              tun["auto_route"] as? Bool == true,
              tunHasIPv6(config) == hostIPv6 else { throw VPNOnlyError.unsupported("managed TUN") }
        for key in tun.keys where key.contains("route_address") || key.contains("exclude") || key.hasPrefix("include_") {
            throw VPNOnlyError.conflict(key)
        }
        let names = policy.domains
        let pools = names.isEmpty ? [] : Array(VPNOnlyPolicy.pools.prefix(hostIPv6 ? 2 : 1))
        let targets = policy.addresses.filter { hostIPv6 || !$0.contains(":") } + pools
        guard !targets.isEmpty else { throw VPNOnlyError.unsupported("IPv6 unavailable") }
        let protected = try (policy.addresses + VPNOnlyPolicy.pools).map(GuardPrefix.init)
        let addresses = tun["address"] as? [String] ?? (tun["address"] as? String).map { [$0] } ?? []
        guard !addresses.isEmpty else { throw VPNOnlyError.unsupported("TUN address") }
        for address in addresses {
            let subnet = try GuardPrefix(address)
            if protected.contains(where: subnet.overlaps) { throw VPNOnlyError.conflict(address) }
        }
        let vpn = try safeVPN(config, protected: protected, policy: policy)
        tun["route_address"] = targets
        tun["dns_mode"] = "disabled"
        tun.removeValue(forKey: "dns_address")
        var result = config
        // Only the validated dependencies may run in the dedicated tunnel. In particular,
        // an unrelated group can reference an endpoint and must not survive without it.
        result.removeValue(forKey: "endpoints")
        if let vpn, let outbounds = config["outbounds"] as? [JSON] {
            result["outbounds"] = outbounds.filter { vpn.tags.contains($0["tag"] as? String ?? "") }
        }
        var route: JSON = ["auto_detect_interface": true]
        var rules = [JSON]()
        var inbounds = [tun]
        let reject: JSON = ["action": "reject"]
        func destination(_ key: String, _ values: [String]) -> JSON {
            var rule: JSON = vpn.map { ["outbound": $0.root] } ?? reject
            rule[key] = values
            return rule
        }
        var dns = config["dns"] as? JSON ?? [:]
        var servers = dns["servers"] as? [JSON] ?? []
        guard dns["fakeip"] == nil, !servers.contains(where: {
            $0["type"] as? String == "fakeip" || $0["tag"] as? String == "guard-fake"
        }) else { throw VPNOnlyError.conflict("fakeip") }
        for server in servers {
            guard let host = server["server"] as? String else { continue }
            if policy.protects(host) || (try? GuardPrefix(host)).map({ protected.contains(where: $0.overlaps) }) == true {
                throw VPNOnlyError.conflict("DNS server")
            }
        }
        if let resolver = (config["route"] as? JSON)?["default_domain_resolver"] {
            route["default_domain_resolver"] = resolver
        }
        if !names.isEmpty {
            guard (1024...65535).contains(dnsPort),
                  ![settings.clashPort, settings.lxdPort].contains(dnsPort),
                  !(inputs + (profile["inbounds"] as? [JSON] ?? [])).contains(where: {
                      $0["listen_port"] as? Int == dnsPort || $0["tag"] as? String == "guard-dns"
                  }) else { throw VPNOnlyError.conflict("guard-dns") }
            inbounds.append(["type": "direct", "tag": "guard-dns", "listen": "127.0.0.1", "listen_port": dnsPort])
            rules.append(["inbound": "guard-dns", "action": "hijack-dns"])
            rules.append(destination("domain_suffix", names))
            rules.append(["ip_cidr": VPNOnlyPolicy.pools, "action": "reject"])
            if servers.isEmpty { servers.append(["type": "local", "tag": "guard-local"]) }
            if servers.count == 1, route["default_domain_resolver"] == nil {
                route["default_domain_resolver"] = servers[0]["tag"] as? String ?? "0"
            }
            var fake: JSON = ["type": "fakeip", "tag": "guard-fake", "inet4_range": pools[0]]
            if hostIPv6 { fake["inet6_range"] = pools[1] }
            servers.append(fake)
            dns["servers"] = servers
            let clients = ["guard-dns", tag]
            var dnsRules = [JSON]()
            if vpn != nil {
                dnsRules.append(["inbound": clients, "domain_suffix": names,
                                 "query_type": hostIPv6 ? ["A", "AAAA"] : ["A"], "server": "guard-fake"])
            }
            dnsRules.append(["inbound": clients, "domain_suffix": names, "action": "predefined"])
            dnsRules.append(["inbound": "guard-dns", "action": "predefined"])
            dns["rules"] = dnsRules + (dns["rules"] as? [JSON] ?? [])
            result["dns"] = dns
            var experimental = config["experimental"] as? JSON ?? [:]
            var cache = experimental["cache_file"] as? JSON ?? [:]
            cache["store_fakeip"] = true
            cache["cache_id"] = "lxpilot-vpn-only"
            experimental["cache_file"] = cache
            result["experimental"] = experimental
        }
        if !policy.addresses.isEmpty { rules.append(destination("ip_cidr", policy.addresses)) }
        // Unmatched traffic should never enter this narrow TUN. Never fall through to Direct.
        rules.append(reject)
        route["rules"] = rules
        route["rule_set"] = (config["route"] as? JSON)?["rule_set"]
        result["route"] = route
        result["inbounds"] = inbounds
        return result
    }

    private static func safeVPN(_ config: JSON, protected: [GuardPrefix],
                                policy: VPNOnlyPolicy) throws -> (root: String, tags: Set<String>)? {
        guard let root = proxyOutboundTag(config) else { return nil }
        let endpoints = Set((config["endpoints"] as? [JSON] ?? []).compactMap { $0["tag"] as? String })
        var nodes = [String: JSON]()
        for node in outboundsAndEndpoints(config) {
            guard let tag = node["tag"] as? String, !tag.isEmpty, nodes[tag] == nil else {
                throw VPNOnlyError.conflict("outbound tag")
            }
            nodes[tag] = node
        }
        var visited = Set<String>(), visiting = Set<String>()
        func check(_ tag: String) throws {
            if visited.contains(tag) { return }
            if endpoints.contains(tag) { throw VPNOnlyError.unsupported("endpoint") }
            guard visiting.insert(tag).inserted, let node = nodes[tag], let type = node["type"] as? String else {
                throw VPNOnlyError.conflict(tag)
            }
            switch type {
            case "selector", "urltest":
                guard let choices = node["outbounds"] as? [String], !choices.isEmpty else {
                    throw VPNOnlyError.conflict(tag)
                }
                if let selected = node["default"] as? String, !selected.isEmpty, !choices.contains(selected) {
                    throw VPNOnlyError.conflict(tag)
                }
                for child in choices { try check(child) }
            case "socks", "http", "vless", "trojan", "shadowsocks", "hysteria2", "tuic", "vmess", "anytls":
                guard let server = node["server"] as? String else { throw VPNOnlyError.conflict(tag) }
                if let address = try? GuardPrefix(server) {
                    if protected.contains(where: address.overlaps) { throw VPNOnlyError.conflict(tag) }
                } else if policy.protects(server) || (try? VPNOnlyPolicy.domain(server)) == nil {
                    throw VPNOnlyError.conflict(tag)
                }
            case "direct": throw VPNOnlyError.unsupported("direct")
            default: throw VPNOnlyError.unsupported("outbound")
            }
            if let detour = node["detour"] as? String { try check(detour) }
            visiting.remove(tag)
            visited.insert(tag)
        }
        try check(root)
        return (root, visited)
    }
}
#endif
