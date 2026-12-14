import Foundation

/// What a lookup of the Wi-Fi network found. `.unknown` is an associated interface whose name
/// nothing would give — seen while the Mac moves between access points of one network. It must
/// not be read as "no Wi-Fi".
package enum WiFiLookup: Equatable {
    case network(String)
    case none
    case unknown

    package static func visible(_ value: String) -> Bool {
        !value.isEmpty && !["<redacted>", "<private>"].contains(value.lowercased())
    }

    package var name: String? {
        if case .network(let name) = self { return name }
        return nil
    }
}

package enum WiFiRules {
    /// The rule in force for a network: its own, or the default action as a rule. A switched-off
    /// rule counts as absent, so the default covers that network too. No Wi-Fi, no rule.
    package static func rule(for ssid: String?, rules: [WiFiRule], fallback: WiFiAction?,
                             autoHome: Bool = false) -> WiFiRule? {
        guard let ssid else { return nil }
        if let own = rules.first(where: { $0.enabled && $0.ssid == ssid && (!autoHome || $0.lxWrtHome != true) }) { return own }
        return fallback.map { WiFiRule(ssid: ssid, action: $0) }
    }

    package static func hasOwnRule(_ ssid: String?, rules: [WiFiRule]) -> Bool {
        rules.contains { $0.enabled && $0.ssid == ssid }
    }

    /// Whether any network at all may get a rule: then the network has to be known before auto-connect.
    package static func anyActive(rules: [WiFiRule], fallback: WiFiAction?) -> Bool {
        fallback != nil || rules.contains { $0.enabled }
    }
}

/// Which network the Mac is on, as far as that can be trusted — the decisions of the Wi-Fi rules
/// without the things they act on. It is fed two kinds of events: a *hint* that the network may
/// have changed (the link, the lease, IPv6, DNS, our own TUN going up — they come in series), and
/// the result of a *lookup* of the network's name, which takes seconds and may be out of date by
/// the time it arrives. It answers with what the caller should do; timers, the lookup itself and
/// the core are the caller's.
package struct WiFiTracker: Equatable {
    /// The network as last named by a lookup.
    package private(set) var currentSSID: String?
    /// The network whose rule was applied last. A rule acts when the Mac enters a network and is
    /// not applied again while it stays there, so a manual start or stop is not overridden.
    package private(set) var appliedSSID: String?
    /// A hint said the network may differ, and no lookup has named it since. Until one does the
    /// network counts as unknown: no route may depend on it.
    package private(set) var pending = false
    /// On Wi-Fi, the name withheld; shown to the user as "the network is being identified".
    package private(set) var unknown = false
    /// Grows with every hint that may mean another network; a lookup started before the latest
    /// one is stale.
    package private(set) var generation = 0
    /// The router behind the Wi-Fi interface when last seen: what tells one network from another
    /// at once, without the name.
    package private(set) var router: String?
    private var retries = 0

    package init(router: String? = nil) {
        self.router = router
    }

    package enum HintEffect: Equatable {
        /// The same router as before: the same network. The name is merely re-checked; nothing
        /// that depends on the network is touched.
        case sameNetwork
        /// Another router, or none yet: the network is unknown until a lookup names it. Routes
        /// that send traffic out directly have to go now, and a pending retry starts over.
        case networkMayDiffer
    }

    package enum LookupEffect: Equatable {
        /// A hint arrived while the lookup ran; that hint has a lookup of its own coming.
        case stale
        /// The name was withheld and nothing suggested the network changed: the old name stands.
        case keepPrevious
        /// The name was withheld after a hint: neither the old name nor "no Wi-Fi" can be trusted.
        case retry(afterSeconds: Int)
        /// The network is named and nothing is due: the same network, no hint to answer.
        case unchanged
        /// The network is named and its rule is due. `changed` — the Mac entered another network
        /// (or left Wi-Fi); otherwise it is the same network confirmed after a hint, which matters
        /// only where the hint took something away.
        case apply(ssid: String?, changed: Bool)
    }

    package mutating func hint(router: String?) -> HintEffect {
        let sameNetwork = router != nil && router == self.router
        self.router = router
        guard !sameNetwork else { return .sameNetwork }
        generation += 1
        pending = true
        unknown = false
        retries = 0
        return .networkMayDiffer
    }

    /// `startedAt` — `generation` as it was when the lookup began; `router` — the router now.
    package mutating func lookupFinished(_ found: WiFiLookup, startedAt: Int, router: String?) -> LookupEffect {
        guard startedAt == generation else { return .stale }
        if found == .unknown {
            guard pending || currentSSID == nil else { return .keepPrevious }
            self.router = router
            pending = true
            unknown = true
            return .retry(afterSeconds: nextRetryDelay())
        }
        retries = 0
        unknown = false
        // The router often resolves only after the hint that announced the network; taken here,
        // with the name, it makes the hints that follow recognisable as the same network.
        self.router = router
        currentSSID = found.name
        let changed = found.name != appliedSSID
        guard changed || pending else { return .unchanged }
        appliedSSID = found.name
        pending = false
        return .apply(ssid: found.name, changed: changed)
    }

    /// The lookup made at launch, before anything else: its network counts as entered. Returns the
    /// delay to ask again after, when the name was withheld.
    package mutating func launchLookup(_ found: WiFiLookup) -> Int? {
        currentSSID = found.name
        appliedSSID = found.name
        guard found == .unknown else { return nil }
        pending = true
        unknown = true
        return nextRetryDelay()
    }

    /// Whether the running core may route everything directly: only on a network that is named
    /// and whose rule says so.
    package func wantsDirectRoutes(_ rule: WiFiRule?) -> Bool {
        !pending && rule?.action == .disconnect
    }

    /// 5, 10, 20, 40 and then every 60 seconds.
    private mutating func nextRetryDelay() -> Int {
        let delay = min(60, 5 << min(retries, 4))
        retries += 1
        return delay
    }
}
