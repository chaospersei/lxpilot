#if LXPILOT_PRIVATE
import Foundation

/// A snapshot consumed by the private controller. The app does not load PF rules itself.
package struct VPNOnlySession {
    package let files: [String: Data]
    package static let tunnelAddress = "172.31.253.1"

    // A profile may originate from a remote subscription. Never allow local file references
    // or external plugins in the root process, including inside nested transports and TLS.
    private static func safe(_ value: Any) -> Bool {
        if let fields = value as? JSON {
            return fields.allSatisfy { key, item in
                let field = key.lowercased()
                return !field.hasSuffix("_path") && !field.hasSuffix("_file")
                    && !["plugin", "plugin_opts", "include", "include_directory", "command", "exec",
                        "working_directory", "key_log_file", "certificate_provider", "extension"].contains(field)
                    && safe(item)
            }
        }
        if let array = value as? [Any] { return array.allSatisfy(safe) }
        return true
    }

    package init(profile: JSON, policy: VPNOnlyPolicy, version: CoreVersion,
                 dnsPort: Int, ipv6: Bool, probe: Bool = false, autoHome: Bool = false) throws {
        guard !policy.isEmpty, (1024...65535).contains(dnsPort) else { throw VPNOnlyError.unsupported("policy") }
        guard !autoHome || (!probe && policy.addresses.isEmpty && !policy.domains.isEmpty) else {
            throw VPNOnlyError.unsupported("home")
        }
        var settings = AppSettings()
        settings.manageInbounds = true
        settings.systemProxyEnabled = false
        settings.autoSelector = false
        settings.tunEnabled = true
        // Never import a profile's file writers, management API, listeners or system services.
        guard profile["services"] == nil else { throw VPNOnlyError.unsupported("services") }
        guard profile["endpoints"] == nil || profile["endpoints"] is [JSON],
              profile["outbounds"] == nil || profile["outbounds"] is [JSON] else {
            throw VPNOnlyError.unsupported("outbounds")
        }
        // Resolve the original route before discarding anything. Dropping an endpoint first
        // could silently change route.final to an unrelated proxy.
        let nodes = profile["outbounds"] as? [JSON] ?? []
        if let final = (profile["route"] as? JSON)?["final"] as? String, !final.isEmpty {
            if (profile["endpoints"] as? [JSON])?.contains(where: { $0["tag"] as? String == final }) == true {
                throw VPNOnlyError.unsupported("endpoint")
            }
            guard nodes.contains(where: { $0["tag"] as? String == final && $0["type"] is String }) else {
                throw VPNOnlyError.conflict("outbound tag")
            }
        }
        guard let root = ConfigBuilder.proxyOutboundTag(profile) else { throw VPNOnlyError.unsupported("VPN") }
        var source: JSON = ["outbounds": nodes, "route": ["final": root]]
        source["endpoints"] = profile["endpoints"]
        let tun: JSON = ["type": "tun", "tag": "guard-tun", "auto_route": true,
                         "address": [Self.tunnelAddress + "/30"] + (ipv6 ? ["fd7a:6c78:7069:2::1/126"] : [])]
        source["inbounds"] = [tun]
        var config = try ConfigBuilder.vpnOnly(source, settings: settings, policy: policy,
                                             hostIPv6: ipv6, version: version, dnsPort: dnsPort)
        guard config["endpoints"] == nil, let selected = config["outbounds"] as? [JSON],
              selected.contains(where: { $0["tag"] as? String == root }) else {
            throw VPNOnlyError.unsupported("VPN")
        }
        guard Self.safe(selected) else { throw VPNOnlyError.unsupported("unsafe outbound") }
        let cache: JSON = ["enabled": true, "store_fakeip": true, "path": "guard.db"]
        config["experimental"] = ["cache_file": cache]
        var routes = policy.addresses + (policy.domains.isEmpty ? [] : VPNOnlyPolicy.pools)
        if probe {
            guard !ipv6, policy.addresses == ["192.0.2.91/32"], policy.domains.count == 1,
                  policy.domains[0].hasSuffix(".private.lxp.test"),
                  nodes.count == 1, nodes[0]["server"] as? String == "127.0.0.1",
                  nodes[0]["type"] as? String == "socks",
                  var inputs = config["inbounds"] as? [JSON] else { throw VPNOnlyError.unsupported("probe") }
            // Only the first synthetic A is used. Do not steal a pool from another active VPN.
            routes = ["198.19.0.2/32", "192.0.2.91/32"]
            inputs[0]["auto_route"] = false
            inputs[0].removeValue(forKey: "route_address")
            config["inbounds"] = inputs
            var route = config["route"] as? JSON ?? [:]
            route["auto_detect_interface"] = false
            config["route"] = route
        }
        let protectHome = autoHome ? try VPNOnlyPF.render(Set(VPNOnlyPF.homePools), path: .blocked) : ""
        let closed = try VPNOnlyPF.render(Set(routes), path: .blocked) + protectHome
        let open = try VPNOnlyPF.render(Set(routes), path: .verifiedTunnel("utun4294967295")) + protectHome
        let targets = routes.filter { ipv6 || !$0.contains(":") }.map { String($0.prefix { $0 != "/" }) }
        var plan = [
            "config.json": try ConfigBuilder.serialize(config),
            "policy.json": try JSONEncoder().encode(policy),
            "closed": Data(closed.utf8), "open": Data(open.utf8),
            "domains": Data(policy.domains.map { $0 + "\n" }.joined().utf8),
            "targets": Data(targets.map { $0 + "\n" }.joined().utf8)
        ]
        if autoHome {
            plan["home4"] = Data(try VPNOnlyPF.home(policy, device: "en4294967295", ipv6: false).utf8)
            plan["home"] = Data(try VPNOnlyPF.home(policy, device: "en4294967295", ipv6: true).utf8)
        }
        files = plan
    }
}
#endif
