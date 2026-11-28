import Foundation

// MARK: - Template for share links

extension ConfigBuilder {
    /// A complete config around a list of nodes: selector + urltest, sniffing, DNS, clash modes.
    package static func template(nodes: [JSON], testURL: String) -> JSON {
        let tags = nodes.compactMap { $0["tag"] as? String }

        let selector: JSON = ["type": "selector", "tag": "proxy", "outbounds": ["auto"] + tags, "default": "auto"]
        let urltest: JSON = ["type": "urltest", "tag": "auto", "outbounds": tags, "url": testURL, "interval": "5m"]
        let direct: JSON = ["type": "direct", "tag": "direct"]

        let dnsRemote: JSON = ["type": "https", "tag": "dns-remote", "server": "1.1.1.1", "detour": "proxy"]
        let dnsLocal: JSON = ["type": "local", "tag": "dns-local"]
        let dns: JSON = ["servers": [dnsRemote, dnsLocal], "final": "dns-remote", "strategy": "prefer_ipv4"]

        let sniff: JSON = ["action": "sniff"]
        let hijack: JSON = ["protocol": "dns", "action": "hijack-dns"]
        let modeDirect: JSON = ["clash_mode": "Direct", "outbound": "direct"]
        let modeGlobal: JSON = ["clash_mode": "Global", "outbound": "proxy"]
        let privateIP: JSON = ["ip_is_private": true, "outbound": "direct"]
        let route: JSON = [
            "rules": [sniff, hijack, modeDirect, modeGlobal, privateIP],
            "final": "proxy",
            "auto_detect_interface": true,
            "default_domain_resolver": "dns-local",
        ]

        let clash: JSON = ["default_mode": "Rule"]
        let experimental: JSON = ["clash_api": clash]

        // WireGuard / AmneziaWG nodes are endpoints, not outbounds; groups address both by tag.
        let endpoints = nodes.filter { endpointTypes.contains(($0["type"] as? String) ?? "") }
        let outbounds = nodes.filter { !endpointTypes.contains(($0["type"] as? String) ?? "") }
        var config: JSON = [
            "dns": dns,
            "outbounds": [selector, urltest, direct] + outbounds,
            "route": route,
            "experimental": experimental,
        ]
        if !endpoints.isEmpty { config["endpoints"] = endpoints }
        return config
    }
}
