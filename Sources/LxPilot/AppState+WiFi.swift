import SwiftUI
import LxPilotCore

// The Wi-Fi rules: following the network, and the routing mode. The two commands the rules
// end in (`applyWiFiRule`, `applyWiFiRouting`) live with the command queue in AppState.swift.
extension AppState {
    // MARK: - Wi-Fi rules

    var protectionOwnsNetwork: Bool {
        #if LXPILOT_PRIVATE
        vpnOnlyBusy || VPNOnlyService.exists || roadOwner != nil
        #else
        false
        #endif
    }

    /// The rule in force for a network: its own, or the default action as a rule. A switched-off
    /// rule counts as absent, so the default covers that network too. No Wi-Fi, no rule.
    func wifiRule(for ssid: String?) -> WiFiRule? {
        #if LXPILOT_PRIVATE
        let autoHome = protection?.automatic == true
        #else
        let autoHome = false
        #endif
        return WiFiRules.rule(for: ssid, rules: settings.wifiRules,
                              fallback: settings.wifiDefault, autoHome: autoHome)
    }

    func hasOwnWiFiRule(_ ssid: String?) -> Bool {
        WiFiRules.hasOwnRule(ssid, rules: settings.wifiRules)
    }

    var wifiRulesActive: Bool {
        WiFiRules.anyActive(rules: settings.wifiRules, fallback: settings.wifiDefault)
    }

    /// A hint from `WiFiMonitor`. Hints come in series — the link, the lease, IPv6, DNS, our own
    /// TUN going up — and most of them are about the network the Mac is already on. The router
    /// tells: with the same one behind the interface nothing is touched and the name is merely
    /// re-checked; with another one, or none yet, the network counts as unknown. In routing mode
    /// the direct routes are then dropped at once, before the network is named: for those seconds
    /// traffic takes the VPN routes instead of leaving in the open.
    func wifiHint() {
        if wifiTracker.hint(router: WiFiMonitor.routerFingerprint) == .networkMayDiffer {
            wifiRetryTask?.cancel()
            if settings.wifiMode == .routing, isRunning, mode == ConfigBuilder.wifiDirectMode || mode.isEmpty {
                Task { await self.setWiFiDirect(false) }
            }
        }
        networkMayHaveChanged()
    }

    /// Hints come in bursts while the Mac associates, and the name is not known until it settles,
    /// so the lookup waits a moment and the last hint wins.
    func networkMayHaveChanged() {
        wifiTask?.cancel()
        wifiTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            // A task of its own: the next hint cancels this one, and that must stop the wait only,
            // not a request to the core or a start that the lookup has already led to.
            Task { await self?.refreshWiFi() }
        }
    }

    /// Looks the network up and, if it is a different one than last time, applies its rule.
    /// Routing mode also re-applies after any hint, since the hint took the direct routes away.
    func refreshWiFi() async {
        let generation = wifiTracker.generation
        let found = await WiFiMonitor.lookup()
        switch wifiTracker.lookupFinished(found, startedAt: generation, router: WiFiMonitor.routerFingerprint) {
        case .stale, .keepPrevious:
            return
        case .retry(let seconds):
            scheduleWiFiRetry(after: seconds)
        case .unchanged:
            wifiRetryTask?.cancel()
        case .apply(let ssid, let changed):
            wifiRetryTask?.cancel()
            if settings.wifiMode == .routing {
                // Also when the network is the same: the hint took the direct routes away.
                await applyWiFiRouting(mayStart: changed)
            } else if changed, let rule = wifiRule(for: ssid) {
                await applyWiFiRule(rule)
            }
        }
    }

    /// Asks again after a lookup that found Wi-Fi but no name, until one gives a name or a hint starts over.
    func scheduleWiFiRetry(after seconds: Int) {
        wifiRetryTask?.cancel()
        wifiRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            Task { await self?.refreshWiFi() }
        }
    }

    // Routing mode: the core stays up on every network, and a "disconnect" network switches it to
    // the clash mode that sends everything out directly.

    /// The mode to leave the direct one for: what was in force before it, else the first other mode.
    var wifiReturnMode: String {
        let direct = ConfigBuilder.wifiDirectMode
        if let saved = settings.wifiSavedMode, saved != direct, modeList.isEmpty || modeList.contains(saved) { return saved }
        return modeList.first(where: { $0 != direct }) ?? "Rule"
    }

    func setWiFiDirect(_ on: Bool) async {
        guard isRunning else { return }
        let direct = ConfigBuilder.wifiDirectMode
        if mode.isEmpty || modeList.isEmpty { await refreshMode() }
        do {
            if on {
                guard mode != direct, modeList.contains(direct) else { return }
                if !mode.isEmpty { settings.wifiSavedMode = mode }
                try await clash.setMode(direct)
                mode = direct
                // A hint that landed during the request saw the old mode and left it alone.
                if wifiTracker.pending { await setWiFiDirect(false) }
            } else {
                guard mode == direct else { return }
                try await clash.setMode(wifiReturnMode)
                // The core ignores a mode it does not know without an error, so look again.
                await refreshMode()
                if mode == direct, let other = modeList.first(where: { $0 != direct }) {
                    try await clash.setMode(other)
                    mode = other
                }
            }
        } catch {
            report(error)
        }
    }

    /// Makes the running core's routes match the network the Mac is on. Until the network is named
    /// the answer is "not direct".
    func syncWiFiRouting() async {
        guard isRunning else { return }
        guard settings.wifiMode == .routing else { return }
        await refreshMode()
        await setWiFiDirect(wifiTracker.wantsDirectRoutes(wifiRule(for: currentSSID)))
    }

    /// Switches between stopping the core and rerouting it; the current network's rule acts at once.
    func setWiFiMode(_ newMode: WiFiMode) async {
        guard settings.wifiMode != newMode else { return }
        if newMode == .power { await setWiFiDirect(false) }   // the mode's rule is about to leave the config
        settings.wifiMode = newMode
        await reload()
        if newMode == .routing {
            await applyWiFiRouting(mayStart: true)
        } else if let rule = wifiRule(for: currentSSID) {
            await applyWiFiRule(rule)
        }
    }

    /// Stores the rules. A rule that now applies to the network the Mac is on acts at once:
    /// adding "отключать" for the current network and seeing nothing happen would read as broken.
    func setWiFiRules(_ rules: [WiFiRule]) async {
        guard settings.wifiRules != rules else { return }
        await changeWiFiSettings { $0.wifiRules = rules }
    }

    func setWiFiDefault(_ action: WiFiAction?) async {
        guard settings.wifiDefault != action else { return }
        await changeWiFiSettings { $0.wifiDefault = action }
    }

    private func changeWiFiSettings(_ change: (inout AppSettings) -> Void) async {
        let before = wifiRule(for: currentSSID)
        change(&settings)
        let after = wifiRule(for: currentSSID)
        guard after?.action != before?.action else { return }
        if settings.wifiMode == .routing {
            await applyWiFiRouting(mayStart: true)
        } else if let after {
            await applyWiFiRule(after)
        }
    }

    func addWiFiRule(ssid: String, action: WiFiAction = .disconnect) async {
        let name = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        guard !settings.wifiRules.contains(where: { $0.ssid == name }) else {
            showError(tr("Сеть «\(name)» уже есть в списке."))
            return
        }
        await setWiFiRules(settings.wifiRules + [WiFiRule(ssid: name, action: action)])
    }

    func updateWiFiRule(_ rule: WiFiRule) async {
        await setWiFiRules(settings.wifiRules.map { $0.id == rule.id ? rule : $0 })
    }

    func removeWiFiRule(_ rule: WiFiRule) async {
        await setWiFiRules(settings.wifiRules.filter { $0.id != rule.id })
    }

    func loadKnownNetworks() async {
        let networks = await WiFiMonitor.knownNetworks()
        if networks != knownNetworks { knownNetworks = networks }
    }
}
