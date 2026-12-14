import Foundation

package enum Engine: String, Codable, CaseIterable, Identifiable {
    case lxd, classic
    package var id: String { rawValue }
    package var title: String {
        switch self {
        case .lxd: return tr("Демон lxd — смена конфига без перезапуска")
        case .classic: return tr("Классический sing-box run")
        }
    }
}

package enum AppearanceMode: String, Codable, CaseIterable, Identifiable {
    case system, light, dark
    package var id: String { rawValue }
    package var title: String {
        switch self {
        case .system: return tr("Как в системе")
        case .light: return tr("Светлая")
        case .dark: return tr("Тёмная")
        }
    }
}

package enum MenuBarStyle: String, Codable, CaseIterable, Identifiable {
    case icon, speed, speedGraph
    package var id: String { rawValue }
    package var title: String {
        switch self {
        case .icon: return tr("Только значок")
        case .speed: return tr("Скорость")
        case .speedGraph: return tr("Скорость и графики")
        }
    }
}

package enum AccentChoice: String, Codable, CaseIterable, Identifiable {
    case indigo, blue, teal, green, orange, pink, purple
    package var id: String { rawValue }
}

/// Forced route for one application's traffic.
package enum AppRouteMode: String, Codable, CaseIterable, Identifiable {
    case proxy, direct
    package var id: String { rawValue }
    package var title: String {
        switch self {
        case .proxy: return tr("Через прокси")
        case .direct: return tr("Напрямую")
        }
    }
}

/// A message for the banner at the top of the window.
package struct Notice: Equatable, Identifiable {
    package enum Kind { case error, info }
    package let id = UUID()
    package var text: String
    package var kind: Kind

    package init(text: String, kind: Kind) {
        self.text = text
        self.kind = kind
    }
}

/// What joining a Wi-Fi network does to the VPN.
package enum WiFiAction: String, Codable, CaseIterable, Identifiable {
    case connect, disconnect
    package var id: String { rawValue }
    package var title: String { title(in: .power) }
    package func title(in mode: WiFiMode) -> String {
        switch (self, mode) {
        case (.connect, .power): return tr("Включать VPN")
        case (.disconnect, .power): return tr("Отключать VPN")
        case (.connect, .routing): return tr("Через VPN")
        case (.disconnect, .routing): return tr("Напрямую")
        }
    }
}

/// How the Wi-Fi rules act: by starting and stopping the core, or by rerouting a core that stays up.
package enum WiFiMode: String, Codable, CaseIterable, Identifiable {
    case power, routing
    package var id: String { rawValue }
    package var title: String {
        switch self {
        case .power: return tr("Отключать VPN")
        case .routing: return tr("Переключать маршрутизацию")
        }
    }
}

/// A rule for one Wi-Fi network, matched by its exact name.
package struct WiFiRule: Codable, Identifiable, Equatable {
    package var id = UUID()
    package var ssid: String
    package var action: WiFiAction = .disconnect
    package var enabled = true
    /// Optional for settings saved before authenticated home automation existed.
    package var lxWrtHome: Bool?

    package init(id: UUID = UUID(), ssid: String, action: WiFiAction = .disconnect, enabled: Bool = true) {
        self.id = id
        self.ssid = ssid
        self.action = action
        self.enabled = enabled
    }
}

/// An application whose connections are routed by a rule placed ahead of the profile's own rules.
package struct AppRule: Codable, Identifiable, Equatable {
    package var id = UUID()
    package var name: String
    /// `/Applications/X.app` — every process inside the bundle matches — or a bare executable path.
    package var path: String
    package var bundleID: String?
    package var mode: AppRouteMode = .proxy
    package var enabled = true

    package init(id: UUID = UUID(), name: String, path: String, bundleID: String? = nil, mode: AppRouteMode = .proxy, enabled: Bool = true) {
        self.id = id
        self.name = name
        self.path = path
        self.bundleID = bundleID
        self.mode = mode
        self.enabled = enabled
    }

    package var isBundle: Bool { path.hasSuffix(".app") }
}

// MARK: - Routing editor

/// What a routing rule matches on; `key` is the sing-box rule field.
package enum RouteMatch: String, Codable, CaseIterable, Identifiable {
    case domainSuffix, domainKeyword, domainFull, domainRegex, ipCIDR, ruleSet, port, sniffedProtocol
    package var id: String { rawValue }

    package var title: String {
        switch self {
        case .domainSuffix: return tr("Домен и поддомены")
        case .domainKeyword: return tr("Домен содержит")
        case .domainFull: return tr("Домен точно")
        case .domainRegex: return tr("Домен по regex")
        case .ipCIDR: return tr("IP / подсеть")
        case .ruleSet: return tr("Набор правил")
        case .port: return tr("Порт")
        case .sniffedProtocol: return tr("Протокол")
        }
    }

    package var key: String {
        switch self {
        case .domainSuffix: return "domain_suffix"
        case .domainKeyword: return "domain_keyword"
        case .domainFull: return "domain"
        case .domainRegex: return "domain_regex"
        case .ipCIDR: return "ip_cidr"
        case .ruleSet: return "rule_set"
        case .port: return "port"
        case .sniffedProtocol: return "protocol"
        }
    }

    package var placeholder: String {
        switch self {
        case .domainSuffix: return "youtube.com, googlevideo.com"
        case .domainKeyword: return "google, telegram"
        case .domainFull: return "api.openai.com"
        case .domainRegex: return "^(.+\\.)?example\\.com$"
        case .ipCIDR: return "10.0.0.0/8, 1.1.1.1"
        case .ruleSet: return "geoip-ru, geosite-ru"
        case .port: return "443, 8443"
        case .sniffedProtocol: return "tls, quic, bittorrent"
        }
    }
}

/// Where matched traffic goes. `outbound` is a tag from the profile (node or group).
package enum RouteTarget: Codable, Equatable, Hashable {
    case proxy, direct, block
    case outbound(String)

    package var title: String {
        switch self {
        case .proxy: return tr("Через прокси")
        case .direct: return tr("Напрямую")
        case .block: return tr("Блокировать")
        case .outbound(let tag): return tag
        }
    }
}

package struct RouteRule: Codable, Identifiable, Equatable {
    package var id = UUID()
    package var match: RouteMatch = .domainSuffix
    package var values: [String] = []
    package var target: RouteTarget = .proxy
    package var enabled = true

    package init(id: UUID = UUID(), match: RouteMatch = .domainSuffix, values: [String] = [], target: RouteTarget = .proxy, enabled: Bool = true) {
        self.id = id
        self.match = match
        self.values = values
        self.target = target
        self.enabled = enabled
    }
}

/// A switchable group of rules: becomes a `clash_mode` of the core and a choice in the mode card.
/// The common group (`isCommon`) has no mode: its rules apply always.
package struct RouteScenario: Codable, Identifiable, Equatable {
    package var id = UUID()
    package var name: String
    package var enabled = true
    package var rules: [RouteRule] = []
    /// Where everything else goes while this scenario is selected; ignored for the common group.
    package var fallback: RouteTarget = .proxy
    package var isCommon = false

    package init(id: UUID = UUID(), name: String, enabled: Bool = true, rules: [RouteRule] = [], fallback: RouteTarget = .proxy, isCommon: Bool = false) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.rules = rules
        self.fallback = fallback
        self.isCommon = isCommon
    }

    /// The common group is named by the app, not by the user, so its name follows the language;
    /// the stored one is only what an older build wrote.
    package var displayName: String { isCommon ? tr("Общие правила") : name }
}

/// A remote rule-set the editor may reference in addition to the ones the profile defines.
package struct RuleSetSource: Codable, Identifiable, Equatable {
    package var id = UUID()
    package var tag: String
    package var url: String
    package var format = "binary"   // binary (.srs) | source (.json)
    package var enabled = true

    package init(id: UUID = UUID(), tag: String, url: String, format: String = "binary", enabled: Bool = true) {
        self.id = id
        self.tag = tag
        self.url = url
        self.format = format
        self.enabled = enabled
    }
}

/// What the TUN interface leaves alone: these addresses keep the Mac's own routes, so their traffic
/// never reaches the core — no rules, no scenarios, no proxy.
package struct TunExclusions: Codable, Equatable {
    /// Rule-set tags; the core takes the IP ranges out of them (`route_exclude_address_set`).
    package var ruleSets: [String] = []
    /// Addresses and CIDR blocks (`route_exclude_address`).
    package var addresses: [String] = []

    package init(ruleSets: [String] = [], addresses: [String] = []) {
        self.ruleSets = ruleSets
        self.addresses = addresses
    }

    package var isEmpty: Bool { ruleSets.isEmpty && addresses.isEmpty }
}

package struct RoutingConfig: Codable, Equatable {
    package var scenarios: [RouteScenario] = [RouteScenario(name: "Общие правила", isCommon: true)]   // l10n: fixed (shown through displayName)
    package var ruleSets: [RuleSetSource] = []
    package var tunExclude = TunExclusions()
    /// After an import: the profile rules the editor can express are dropped from the config the core
    /// gets, so the editor's copies are the only ones and edits there take effect.
    package var replaceProfileRules = false

    package init() {}

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scenarios = try c.decodeIfPresent([RouteScenario].self, forKey: .scenarios) ?? RoutingConfig().scenarios
        ruleSets = try c.decodeIfPresent([RuleSetSource].self, forKey: .ruleSets) ?? []
        replaceProfileRules = try c.decodeIfPresent(Bool.self, forKey: .replaceProfileRules) ?? false
        tunExclude = try c.decodeIfPresent(TunExclusions.self, forKey: .tunExclude) ?? TunExclusions()
        if !scenarios.contains(where: \.isCommon) {
            scenarios.insert(RouteScenario(name: "Общие правила", isCommon: true), at: 0)   // l10n: fixed
        }
    }
}

package struct AppSettings: Codable, Equatable {
    package var engine: Engine = .lxd
    package var tunEnabled = false
    package var systemProxyEnabled = true
    package var manageInbounds = true
    /// Profile without a selector group: add one over all its nodes so they can be switched by hand.
    package var autoSelector = true
    package var allowLAN = false
    package var mixedPort = 7890
    package var clashPort = 19090
    package var clashSecret = AppSettings.randomSecret()
    package var lxdPort = 19191
    package var lxdSecret = AppSettings.randomSecret()
    package var coreChannel: CoreChannel = .stable
    package var tunStack = "mixed"
    package var logLevel = "info"
    package var testURL = "https://www.gstatic.com/generate_204"
    package var bypassDomains = ["localhost", "127.0.0.1", "192.168.0.0/16", "10.0.0.0/8", "172.16.0.0/12", "*.local"]
    package var selectedProfileID: UUID?
    package var autoConnect = false
    package var appearance: AppearanceMode = .system
    package var accent: AccentChoice = .indigo
    package var menuBarStyle: MenuBarStyle = .speedGraph
    /// Popover with the 5-minute chart and the node card when the pointer rests on the status item.
    package var hoverPopover = true
    package var popoverConnections = true
    package var popoverSort: PopoverSort = .speed
    package var appRules: [AppRule] = []
    /// Connect or disconnect on joining a named Wi-Fi network; not a core setting, so not in `runtimeKey`.
    package var wifiRules: [WiFiRule] = []
    /// What joining a Wi-Fi network without a rule of its own does; nil leaves the VPN alone.
    package var wifiDefault: WiFiAction?
    /// `.routing` puts the "everything direct" clash mode into the config; switched hot, not in `runtimeKey`.
    package var wifiMode: WiFiMode = .power
    /// Routing mode: the clash mode in force before the direct one took over, to return to.
    package var wifiSavedMode: String?
    package var routing = RoutingConfig()
    /// Talk to the system LaunchDaemon of sing-box-lx (root, mTLS) instead of running a core process.
    package var useSystemService = false
    package var serviceAddress = ""        // host:port from the pairing invite
    package var serviceFingerprint = ""    // pinned server certificate, sha256 hex
    package var servicePassword = AppSettings.randomSecret()   // passphrase of service/client.p12
    /// Service mode: quitting the app leaves the core (and the system proxy) running; the next
    /// launch adopts it instead of restarting.
    package var keepVPNOnQuit = false
    /// Language of the interface; nil follows the system (see `AppLanguage.preferred`).
    package var language: AppLanguage?

    package init() {}

    // Tolerant decoding: a settings file written by an older build keeps working.
    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        engine = try c.decodeIfPresent(Engine.self, forKey: .engine) ?? d.engine
        tunEnabled = try c.decodeIfPresent(Bool.self, forKey: .tunEnabled) ?? d.tunEnabled
        systemProxyEnabled = try c.decodeIfPresent(Bool.self, forKey: .systemProxyEnabled) ?? d.systemProxyEnabled
        manageInbounds = try c.decodeIfPresent(Bool.self, forKey: .manageInbounds) ?? d.manageInbounds
        autoSelector = try c.decodeIfPresent(Bool.self, forKey: .autoSelector) ?? d.autoSelector
        allowLAN = try c.decodeIfPresent(Bool.self, forKey: .allowLAN) ?? d.allowLAN
        mixedPort = try c.decodeIfPresent(Int.self, forKey: .mixedPort) ?? d.mixedPort
        clashPort = try c.decodeIfPresent(Int.self, forKey: .clashPort) ?? d.clashPort
        clashSecret = try c.decodeIfPresent(String.self, forKey: .clashSecret) ?? d.clashSecret
        lxdPort = try c.decodeIfPresent(Int.self, forKey: .lxdPort) ?? d.lxdPort
        lxdSecret = try c.decodeIfPresent(String.self, forKey: .lxdSecret) ?? d.lxdSecret
        coreChannel = try c.decodeIfPresent(CoreChannel.self, forKey: .coreChannel) ?? d.coreChannel
        tunStack = try c.decodeIfPresent(String.self, forKey: .tunStack) ?? d.tunStack
        logLevel = try c.decodeIfPresent(String.self, forKey: .logLevel) ?? d.logLevel
        testURL = try c.decodeIfPresent(String.self, forKey: .testURL) ?? d.testURL
        bypassDomains = try c.decodeIfPresent([String].self, forKey: .bypassDomains) ?? d.bypassDomains
        selectedProfileID = try c.decodeIfPresent(UUID.self, forKey: .selectedProfileID)
        autoConnect = try c.decodeIfPresent(Bool.self, forKey: .autoConnect) ?? d.autoConnect
        appearance = try c.decodeIfPresent(AppearanceMode.self, forKey: .appearance) ?? d.appearance
        accent = try c.decodeIfPresent(AccentChoice.self, forKey: .accent) ?? d.accent
        menuBarStyle = try c.decodeIfPresent(MenuBarStyle.self, forKey: .menuBarStyle) ?? d.menuBarStyle
        hoverPopover = try c.decodeIfPresent(Bool.self, forKey: .hoverPopover) ?? d.hoverPopover
        popoverConnections = try c.decodeIfPresent(Bool.self, forKey: .popoverConnections) ?? d.popoverConnections
        popoverSort = try c.decodeIfPresent(PopoverSort.self, forKey: .popoverSort) ?? d.popoverSort
        appRules = try c.decodeIfPresent([AppRule].self, forKey: .appRules) ?? d.appRules
        wifiRules = try c.decodeIfPresent([WiFiRule].self, forKey: .wifiRules) ?? d.wifiRules
        wifiDefault = try c.decodeIfPresent(WiFiAction.self, forKey: .wifiDefault)
        wifiMode = try c.decodeIfPresent(WiFiMode.self, forKey: .wifiMode) ?? d.wifiMode
        wifiSavedMode = try c.decodeIfPresent(String.self, forKey: .wifiSavedMode)
        routing = try c.decodeIfPresent(RoutingConfig.self, forKey: .routing) ?? d.routing
        useSystemService = try c.decodeIfPresent(Bool.self, forKey: .useSystemService) ?? d.useSystemService
        serviceAddress = try c.decodeIfPresent(String.self, forKey: .serviceAddress) ?? d.serviceAddress
        serviceFingerprint = try c.decodeIfPresent(String.self, forKey: .serviceFingerprint) ?? d.serviceFingerprint
        servicePassword = try c.decodeIfPresent(String.self, forKey: .servicePassword) ?? d.servicePassword
        keepVPNOnQuit = try c.decodeIfPresent(Bool.self, forKey: .keepVPNOnQuit) ?? d.keepVPNOnQuit
        // A language this build does not know must not cost the user the rest of the settings.
        language = (try? c.decodeIfPresent(AppLanguage.self, forKey: .language)) ?? nil
    }

    package var servicePaired: Bool { !serviceAddress.isEmpty && !serviceFingerprint.isEmpty }
    /// The core runs as root: either our root launch for TUN or the system service.
    package var runsAsRoot: Bool { tunEnabled || useSystemService }
    /// Config changes go through POST /admin/apply instead of a process restart.
    package var hotApply: Bool { useSystemService || engine == .lxd }

    package static func randomSecret() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// Everything that only takes effect when the core is (re)started.
    package var runtimeKey: String {
        [engine.rawValue, "\(manageInbounds)", "\(allowLAN)", "\(mixedPort)", "\(clashPort)", clashSecret,
         "\(lxdPort)", lxdSecret, tunStack, logLevel, "\(useSystemService)", serviceAddress, serviceFingerprint].joined(separator: "|")
    }
}

package struct Profile: Codable, Identifiable, Equatable {
    package var id = UUID()
    package var name: String
    package var url: String?
    package var updatedAt = Date()
    package var nodeCount = 0
    package var upload: Int64?
    package var download: Int64?
    package var total: Int64?
    package var expire: Date?

    package init(id: UUID = UUID(), name: String, url: String? = nil, updatedAt: Date = Date(), nodeCount: Int = 0, upload: Int64? = nil, download: Int64? = nil, total: Int64? = nil, expire: Date? = nil) {
        self.id = id
        self.name = name
        self.url = url
        self.updatedAt = updatedAt
        self.nodeCount = nodeCount
        self.upload = upload
        self.download = download
        self.total = total
        self.expire = expire
    }

    package var fileURL: URL { Paths.profilesDir.appendingPathComponent("\(id.uuidString).json") }
}

package enum CoreState: Equatable {
    case stopped, starting, running, stopping
    case failed(String)
}

package enum Page: String, CaseIterable, Identifiable {
    case dashboard, proxies, routes, apps, networks, profiles, connections, logs, tools
    package var id: String { rawValue }
    package var title: String {
        switch self {
        case .dashboard: return tr("Панель")
        case .proxies: return tr("Прокси")
        case .routes: return tr("Маршруты")
        case .apps: return tr("Приложения")
        case .networks: return tr("Сети")
        case .profiles: return tr("Профили")
        case .connections: return tr("Соединения")
        case .logs: return tr("Логи")
        case .tools: return tr("Инструменты")
        }
    }
    package var icon: String {
        switch self {
        case .dashboard: return "square.grid.2x2"
        case .proxies: return "point.3.connected.trianglepath.dotted"
        case .routes: return "arrow.triangle.swap"
        case .apps: return "app.badge.checkmark"
        case .networks: return "wifi"
        case .profiles: return "folder"
        case .connections: return "arrow.left.arrow.right"
        case .logs: return "doc.text"
        case .tools: return "wrench.and.screwdriver"
        }
    }
}

package struct ProxyGroup: Identifiable, Equatable {
    package let name: String
    package let type: String
    package var now: String
    package let all: [String]

    package init(name: String, type: String, now: String, all: [String]) {
        self.name = name
        self.type = type
        self.now = now
        self.all = all
    }
    package var id: String { name }
    package var isSelectable: Bool { type.lowercased() == "selector" }
}

/// How a `urltest` group of the lx core picks its node (`mode`, since 1.14.4-lx.40). The Clash API
/// reports every such group as `URLTest` with one `now`, whatever the mode.
package enum GroupMode: Equatable, Sendable {
    /// The fastest node, switching when another is faster by more than `tolerance`.
    case fastest
    /// `fastest` with `tolerance: false`: stays on its node until the node fails.
    case hold
    /// Spreads connections over a pool of nodes; `now` is only one of them.
    case balancer
    /// The first live node in the order of the list; the nodes below it are not probed.
    case failover

    package var title: String {
        switch self {
        case .fastest: return tr("самый быстрый")
        case .hold: return tr("до отказа узла")
        case .balancer: return tr("балансировщик")
        case .failover: return tr("резерв по порядку")
        }
    }
}

package struct SpeedSample: Identifiable {
    package let id: Int
    package let up: Double
    package let down: Double

    package init(id: Int, up: Double, down: Double) {
        self.id = id
        self.up = up
        self.down = down
    }
}

package struct LogLine: Identifiable {
    package let id: Int
    package let time: Date
    package let level: String
    package let text: String

    package init(id: Int, time: Date, level: String, text: String) {
        self.id = id
        self.time = time
        self.level = level
        self.text = text
    }
}

/// The node that carries "proxy" traffic right now: the selector chain resolved through `now`.
/// Order of the connection list in the status item popover.
package enum PopoverSort: String, Codable, CaseIterable, Identifiable {
    case speed, duration, volume
    package var id: String { rawValue }
    package var title: String {
        switch self {
        case .speed: return tr("По скорости")
        case .duration: return tr("По продолжительности")
        case .volume: return tr("По объёму")
        }
    }
}

package struct CurrentNode: Equatable {
    package let tag: String
    package let type: String
    package let transport: String?
    package let tls: Bool
    package let reality: Bool
    package var server: String?
    package var port: Int?

    package var serverText: String {
        guard let server, !server.isEmpty else { return "—" }
        return port.map { "\(server):\($0)" } ?? server
    }

    package var protocolText: String {
        let names = ["vless": "VLESS", "vmess": "VMess", "trojan": "Trojan", "shadowsocks": "Shadowsocks",
                     "hysteria2": "Hysteria2", "hysteria": "Hysteria", "tuic": "TUIC", "wireguard": "WireGuard",
                     "openvpn-client": "OpenVPN", "openconnect": "OpenConnect", "trusttunnel": "TrustTunnel",
                     "masque-client": "MASQUE Client", "masque": "MASQUE", "tailscale": "Tailscale",
                     "ssh": "SSH", "http": "HTTP", "socks": "SOCKS", "direct": "Direct", "anytls": "AnyTLS"]
        var parts = [names[type.lowercased()] ?? type]
        if let transport, !transport.isEmpty { parts.append(transport) }
        if reality { parts.append("Reality") } else if tls { parts.append("TLS") }
        return parts.joined(separator: " · ")
    }
}

package struct IPInfo: Decodable {
    package let ip: String?
    package let country: String?
    package let country_code: String?
    package let city: String?
}

/// Display name of a clash mode: the built-in ones and the app's own direct mode are translated,
/// a scenario keeps its own name.
package func modeTitle(_ mode: String) -> String {
    switch mode.lowercased() {
    case "rule": return tr("По правилам")
    case "global": return tr("Глобально")
    case "direct": return tr("Напрямую")
    case ConfigBuilder.wifiDirectMode.lowercased(): return tr("Напрямую (Wi-Fi)")
    default: return mode
    }
}
