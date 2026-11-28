import SwiftUI
import AppKit
import UniformTypeIdentifiers
import LxPilotCore

// What the user routes by hand: per-app rules, the routing editor, the dashboard switches.
extension AppState {
    // MARK: - Per-app routing

    func setAutoSelector(_ enabled: Bool) async {
        guard settings.autoSelector != enabled else { return }
        settings.autoSelector = enabled
        if isRunning { await reload() }
    }

    /// Replaces the rule list and pushes it to the running core (hot apply with lxd, restart with classic).
    func setAppRules(_ rules: [AppRule]) async {
        guard settings.appRules != rules else { return }
        settings.appRules = rules
        if isRunning { await reload() }
    }

    func addAppRule(url: URL, mode: AppRouteMode = .proxy) async {
        let path = url.standardizedFileURL.path
        guard !settings.appRules.contains(where: { $0.path == path }) else {
            showError("«\(url.deletingPathExtension().lastPathComponent)» уже есть в списке.")
            return
        }
        let bundle = Bundle(url: url)
        let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        let rule = AppRule(name: name, path: path, bundleID: bundle?.bundleIdentifier, mode: mode)
        await setAppRules(settings.appRules + [rule])
    }

    func updateAppRule(_ rule: AppRule) async {
        guard let index = settings.appRules.firstIndex(where: { $0.id == rule.id }) else { return }
        var rules = settings.appRules
        rules[index] = rule
        await setAppRules(rules)
    }

    func removeAppRule(_ rule: AppRule) async {
        await setAppRules(settings.appRules.filter { $0.id != rule.id })
    }

    /// Applications with a Dock presence; the ones already listed are skipped.
    var runningAppCandidates: [(name: String, url: URL)] {
        let listed = Set(settings.appRules.map(\.path))
        var seen: Set<String> = []
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> (name: String, url: URL)? in
                guard let url = app.bundleURL, let name = app.localizedName else { return nil }
                let path = url.standardizedFileURL.path
                guard !listed.contains(path), seen.insert(path).inserted, path != Bundle.main.bundleURL.path else { return nil }
                return (name, url)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func chooseApp() async {
        let panel = NSOpenPanel()
        panel.title = "Выберите приложение"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle, .unixExecutable]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { await addAppRule(url: url) }
    }

    // MARK: - Routing editor

    /// Stores the editor state at once and pushes it to the running core a moment later, so a burst
    /// of edits becomes one apply.
    func setRouting(_ routing: RoutingConfig) {
        guard settings.routing != routing else { return }
        settings.routing = routing
        routingApplyTask?.cancel()
        routingApplyTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled, let self, self.isRunning else { return }
            await self.reload()
        }
    }

    /// The selected profile as JSON (the running config when connected), for pickers in the editor.
    var profileConfig: JSON? {
        if let activeConfig { return activeConfig }
        return storedProfileConfig
    }

    /// The profile file as written, without the overlay: what the "Правила профиля" list shows.
    var storedProfileConfig: JSON? {
        guard let profile = currentProfile, let text = try? String(contentsOf: profile.fileURL, encoding: .utf8) else { return nil }
        return ConfigBuilder.parseJSON(text)
    }

    /// Copies the profile's expressible rules into the editor: rules without a mode go to the common
    /// group, rules with `clash_mode` to a scenario of that name (created when missing), and a
    /// mode-only rule becomes that scenario's fallback. Rules already present are not duplicated.
    /// Afterwards the originals are dropped from the config the core gets (`replaceProfileRules`).
    func importProfileRules() {
        guard let config = storedProfileConfig else { return }
        var routing = settings.routing
        var imported = 0
        var skipped = 0

        func scenarioIndex(_ mode: String?) -> Int {
            guard let mode else { return routing.scenarios.firstIndex(where: \.isCommon) ?? 0 }
            if let i = routing.scenarios.firstIndex(where: { !$0.isCommon && $0.name.lowercased() == mode.lowercased() }) { return i }
            routing.scenarios.append(RouteScenario(name: mode))
            imported += 1     // a new scenario counts even when its rules add nothing
            return routing.scenarios.count - 1
        }

        for item in ConfigBuilder.profileRules(config) {
            switch item.converted {
            case .rule(let rule, let mode):
                let i = scenarioIndex(mode)
                let exists = routing.scenarios[i].rules.contains {
                    $0.match == rule.match && $0.values == rule.values && $0.target == rule.target
                }
                if !exists {
                    routing.scenarios[i].rules.append(rule)
                    imported += 1
                }
            case .fallback(let target, let mode):
                routing.scenarios[scenarioIndex(mode)].fallback = target
            case nil:
                if item.role == .route { skipped += 1 }
            }
        }
        routing.replaceProfileRules = true
        setRouting(routing)

        var text = imported == 0
            ? "Новых правил нет: всё выражаемое уже есть в редакторе."
            : "Импортировано \(imported) " + plural(imported, "правило", "правила", "правил") + "."
        if skipped > 0 {
            text += " \(skipped) " + plural(skipped, "правило", "правила", "правил") + " в редакторе не выражается (несколько условий, логические правила, действия lx) — " + (skipped == 1 ? "оно остаётся" : "они остаются") + " в профиле и действуют после правил редактора."
        }
        showInfo(text)
    }

    // MARK: - Dashboard switches

    func setTun(_ enabled: Bool) async {
        guard settings.tunEnabled != enabled else { return }
        settings.tunEnabled = enabled
        // With TUN the whole Mac already goes through the core; a system proxy on top is redundant and
        // would outlive a crash of the root core, so it is switched off together with the toggle.
        if enabled, settings.systemProxyEnabled {
            settings.systemProxyEnabled = false
            if isRunning { await applySystemProxy(false) }
        }
        if isRunning {
            // The system service is root already: TUN is just a different config. Our own process
            // must be relaunched at the other privilege level.
            if settings.useSystemService { await reload() } else { await restart() }
        }
    }

    func setSystemProxy(_ enabled: Bool) async {
        guard settings.systemProxyEnabled != enabled else { return }
        settings.systemProxyEnabled = enabled
        if isRunning { await applySystemProxy(enabled) }
    }

    func applySystemProxy(_ enabled: Bool) async {
        let dirty = UserDefaults.standard.bool(forKey: AppState.proxyDirtyKey)
        if !enabled && !dirty { return }
        let port = (runningSettings ?? settings).mixedPort
        let bypass = settings.bypassDomains
        let failure = await Task.detached { () -> String? in
            enabled ? SystemProxy.enable(port: port, bypass: bypass) : SystemProxy.disable()
        }.value
        UserDefaults.standard.set(enabled, forKey: AppState.proxyDirtyKey)
        if let failure { showError(failure) }
    }

    func setMode(_ newMode: String) async {
        guard isRunning else { return }
        do {
            try await clash.setMode(newMode)
            mode = newMode
        } catch {
            report(error)
        }
    }
}
