import SwiftUI
import Security
import AppKit
import UniformTypeIdentifiers
import LxPilotCore

@MainActor
@Observable
final class AppState {
    static let shared = AppState()

    // Persistent
    var settings: AppSettings {
        didSet {
            if settings != oldValue { persistSettings() }
            if settings.selectedProfileID != oldValue.selectedProfileID { refreshProfileSnapshot() }
        }
    }
    var profiles: [Profile] = [] {
        didSet { refreshProfileSnapshot() }
    }
    /// What the Routes page shows of the selected profile; recomputed when the profile, its file
    /// or the running config changes (`refreshProfileSnapshot`).
    private(set) var profileSnapshot = ProfileSnapshot.empty

    // Navigation / messages
    var page: Page = .dashboard {
        didSet { if page == .logs { logStore.flush() } }
    }
    /// The one message shown in the banner at the top of the window; nothing in the app is modal.
    var notice: Notice?
    /// Column sort of the connections table. Kept here, not in the page: a page's own state is
    /// dropped whenever the page or the window goes away.
    var connectionSort: [KeyPathComparator<ConnectionRow>] = []

    // Core
    var coreState: CoreState = .stopped
    var coreVersion = ""
    var coreInstalled = false
    var installing = false
    var serviceStatus: ServiceStatus = .unknown(-1)
    var serviceStatusText = ""
    var serviceBusy = false
    var serviceCoreVersion = ""      // what the paired service runs, from /admin/info
    var serviceCanUpdate = false     // the service has the `update` command (`sing-box lxd update`)
    var serviceUpdateLine = ""       // the updater's last line of output while it runs
    var installStatus = ""
    /// When the running core came up: the stop button and the popover count from it. For a core
    /// adopted from the system service it is the core's own start, not the app's.
    var startedAt: Date?

    // Live data
    var groups: [ProxyGroup] = []
    var proxyTypes: [String: String] = [:]
    var delays: [String: Int] = [:]
    var testingGroups: Set<String> = []
    let live = LiveStats()
    let logStore = LogStore()
    /// Hidden windows skip foreground polling even when a sheet keeps its presenter alive.
    var windowVisible = true
    var windowHasSheet = false
    /// The status item popover is open: it needs the connection list and a one-second poll.
    @ObservationIgnored var popoverVisible = false
    var mode = ""
    var modeList: [String] = []
    var ipInfo: IPInfo?
    var ipLoading = false
    var proxyProbe: ProxyChecker.Result?

    // Wi-Fi rules
    var currentSSID: String?
    /// The last thing a Wi-Fi rule did, with the time: shown on the "Сети" page.
    var wifiNote: String?
    /// The Mac is on Wi-Fi but the network's name could not be had; lookups go on.
    var wifiUnknown = false
    var knownNetworks: [String] = []
    var probing = false
    /// The config the running core was given (profile + overlay), for node details the Clash API lacks.
    private(set) var activeConfig: JSON?
    @ObservationIgnored var probedNode: String?
    @ObservationIgnored var autoTestedGroups: Set<String> = []
    @ObservationIgnored var routingApplyTask: Task<Void, Never>?

    let core: CoreManager

    var runningSettings: AppSettings?
    /// Every command to the core goes through here, one at a time. `start`, `stop`, `restart`,
    /// `reload` and the Wi-Fi rules queue themselves; the `perform…` methods are what runs inside
    /// a queued job and must never be called from outside one, nor call the queued forms.
    private let commands = SerialQueue()
    @ObservationIgnored var pollTask: Task<Void, Never>?
    @ObservationIgnored var logTask: Task<Void, Never>?
    @ObservationIgnored var pollFailures = 0
    @ObservationIgnored var traffic = TrafficMeter()
    @ObservationIgnored var ipv6Follower = IPv6Follower()
    @ObservationIgnored var logFlushScheduled = false
    @ObservationIgnored var nextProxyRefresh = Date.distantPast
    @ObservationIgnored var nextResourceSample = Date.distantPast
    @ObservationIgnored var nextProbe = Date.distantFuture
    @ObservationIgnored private var bootstrapped = false
    private let wifi = WiFiMonitor()
    func requestNetworkName() { wifi.requestNetworkName() }
    @ObservationIgnored var wifiTask: Task<Void, Never>?
    /// Which network the Mac is on and whether that can be trusted. It decides; this class looks
    /// the name up, keeps the timers and acts on the core. `currentSSID` and `wifiUnknown` are
    /// its published copies for the views.
    @ObservationIgnored var wifiTracker = WiFiTracker() {
        didSet {
            let name = wifiTracker.unknown ? nil : wifiTracker.currentSSID
            if name != currentSSID { currentSSID = name }
            if wifiTracker.unknown != wifiUnknown { wifiUnknown = wifiTracker.unknown }
        }
    }
    @ObservationIgnored var wifiRetryTask: Task<Void, Never>?
    /// What the running TUN config assumed about the Mac's own IPv6; nil without TUN.
    @ObservationIgnored var tunHostIPv6: Bool?

    static let proxyDirtyKey = "systemProxyDirty"

    /// The language the interface speaks now; `settings.language` is the choice, nil there meaning
    /// "as the system". The window is rebuilt when this changes.
    var language: AppLanguage

    private init() {
        core = CoreManager()
        let loaded = AppState.loadSettings()
        let resolved = AppState.resolveLanguage(loaded.language)
        L10n.language = resolved   // before anything below words a message
        settings = loaded
        language = resolved
        profiles = AppState.loadProfiles()
        coreInstalled = core.binaryExists
        core.onUnexpectedExit = { [weak self] message in self?.coreDied(message) }
        refreshProfileSnapshot()
    }

    /// Also called when the Routes page opens: the profile file may have been edited outside the app.
    func refreshProfileSnapshot() {
        let snapshot = ProfileSnapshot(stored: storedProfileConfig, effective: activeConfig)
        if snapshot != profileSnapshot { profileSnapshot = snapshot }
    }

    // MARK: - Derived

    var accent: Color { settings.accent.color }
    #if LXPILOT_PRIVATE
    var vpnOnlyBusy = false
    var protection: VPNOnlyRoad.Session?
    @ObservationIgnored var road = VPNOnlyRoad()
    @ObservationIgnored var roadTask: Task<Void, Never>?
    #endif
    var isRunning: Bool { coreState == .running }
    var isBusy: Bool { coreState == .starting || coreState == .stopping }

    /// The menu bar blinks red while this holds: the last start failed (or the core died), or the
    /// core runs but the latency probe through it cannot reach the test URL.
    var connectionFault: String? {
        if case .failed(let message) = coreState { return message }
        guard isRunning, let probe = proxyProbe, let error = probe.error else { return nil }
        return tr("Проверка соединения не прошла: \(error)")
    }
    var currentProfile: Profile? { profiles.first { $0.id == settings.selectedProfileID } }
    var needsRestart: Bool {
        guard isRunning, let running = runningSettings else { return false }
        return running.runtimeKey != settings.runtimeKey
    }
    @ObservationIgnored var cachedIdentity: (password: String, identity: SecIdentity)?
    @ObservationIgnored var plannedCache: (key: String, node: CurrentNode?)?

    // MARK: - Launch / quit

    func bootstrap() async {
        guard !bootstrapped else { return }
        bootstrapped = true
        await refreshVersion()
        await refreshServiceStatus()
        #if DEBUG
        // The self-tests drive the app themselves: no auto-connect, no Wi-Fi rules, no proxy cleanup.
        let environment = ProcessInfo.processInfo.environment
        if environment["LXPILOT_SELFTEST_WINDOW"] == "1" || environment["LXPILOT_SELFTEST_CORE"] == "1" || environment["LXPILOT_SELFTEST_SERVICE"] != nil
            || environment["LXPILOT_SELFTEST_PAGES"] != nil { return }
        #endif
        // The path monitor reports once as it starts; with the router known that is not a change.
        wifiTracker = WiFiTracker(router: WiFiMonitor.routerFingerprint)
        wifi.start { [weak self] in self?.wifiHint() }
        #if LXPILOT_PRIVATE
        protection = VPNOnlyService.observation
        defer { watchProtection() }
        #endif
        // With rules present the network decides before auto-connect does: a "disconnect" network
        // must not see the VPN come up first. Without rules the lookup runs on the side.
        var rule: WiFiRule?
        let routing = settings.wifiMode == .routing
        if wifiRulesActive && !protectionOwnsNetwork {
            let found = await WiFiMonitor.lookup()
            let retry = wifiTracker.launchLookup(found)
            rule = wifiRule(for: found.name)
            if let retry { scheduleWiFiRetry(after: retry) }
        } else {
            networkMayHaveChanged()
        }
        if await adoptRunningCore() {
            if routing {
                await syncWiFiRouting()
            } else if let rule, rule.action == .disconnect {
                await applyWiFiRule(rule)
            }
            return
        }
        // A previous run that crashed may have left the system proxy pointing at a dead port.
        if UserDefaults.standard.bool(forKey: AppState.proxyDirtyKey) {
            _ = await Task.detached { SystemProxy.disable() }.value
            UserDefaults.standard.set(false, forKey: AppState.proxyDirtyKey)
        }
        guard !protectionOwnsNetwork, coreInstalled, currentProfile != nil else { return }
        if let rule {
            if routing { await applyWiFiRouting(mayStart: true) } else { await applyWiFiRule(rule) }
        } else if settings.autoConnect {
            await start()
        }
    }

    /// Service mode: a core left running by the previous run ("keep VPN on quit", or a crash) is
    /// taken over as is — its config is the one we applied last, `runtime/config.json`.
    private func adoptRunningCore() async -> Bool {
        guard coreState == .stopped, settings.useSystemService, await core.adoptService(settings: settings) else { return false }
        runningSettings = settings
        coreState = .running
        if let text = try? String(contentsOf: Paths.runConfig, encoding: .utf8) { activeConfig = ConfigBuilder.parseJSON(text) }
        refreshProfileSnapshot()
        // The network may have changed while nobody was watching; the poll compares and reloads.
        tunHostIPv6 = settings.tunEnabled && settings.manageInbounds ? ConfigBuilder.tunHasIPv6(activeConfig) : nil
        let uptime = (try? await lxd?.stats())?.coreUptimeSeconds ?? 0
        startedAt = Date().addingTimeInterval(-uptime)
        if settings.systemProxyEnabled {
            // Re-set even if the flag says it is on: the port may have changed, and it is idempotent.
            await applySystemProxy(true)
        } else if UserDefaults.standard.bool(forKey: AppState.proxyDirtyKey) {
            await applySystemProxy(false)
        }
        beginMonitoring()
        return true
    }

    func shutdownSync() {
        pollTask?.cancel()
        logTask?.cancel()
        let keep = isRunning && settings.keepVPNOnQuit && core.viaService && !protectionOwnsNetwork
        // Nobody watches the network after we quit, and the core remembers its mode across restarts:
        // direct routes must not outlive the app.
        if isRunning, mode == ConfigBuilder.wifiDirectMode { clash.setModeSync(wifiReturnMode) }
        core.stopSync(keepServiceCore: keep)
        // With the core kept, the proxy stays too; the dirty flag then tells the next launch to adopt rather than clean up.
        if !keep, UserDefaults.standard.bool(forKey: AppState.proxyDirtyKey) {
            SystemProxy.disable()
            UserDefaults.standard.set(false, forKey: AppState.proxyDirtyKey)
        }
    }

    // MARK: - Core lifecycle

    func toggle() async {
        switch coreState {
        case .running: await stop()
        case .stopped, .failed: await start()
        default: break
        }
    }

    func start() async {
        await commands.run {
            await self.performStart()
            #if LXPILOT_PRIVATE
            self.recordManualPower(true)
            #endif
        }
    }

    func stop() async {
        await commands.run {
            await self.performStop()
            #if LXPILOT_PRIVATE
            self.recordManualPower(false)
            #endif
        }
    }

    func restart() async {
        await commands.run { await self.performRestart() }
    }

    #if LXPILOT_PRIVATE
    // Sample the controller inside the queue. An earlier command may have waited
    // for the service long enough for the Mac to return home or the session to end.
    func followProtection() async {
        await commands.run {
            switch self.protectionCommand() {
            case .none: return
            case .stop: await self.performStop()
            case .start: await self.performStart()
            case .syncRouting: await self.syncWiFiRouting()
            }
        }
    }
    #endif

    /// Queued like the other core commands: nothing may start, stop or reload the core while the
    /// service swaps its binary and restarts.
    func updateServiceCore() async {
        await commands.run {
            if await self.performServiceUpdate() { await self.performRestart() }
        }
    }

    /// Pushes the current profile + settings to a running core. Asked for in bursts (the routing
    /// editor, the Wi-Fi mode, IPv6 coming and going): requests still waiting become one reload.
    func reload() async {
        await commands.runCoalesced("reload") { await self.performReload() }
    }

    private func performStart() async {
        #if LXPILOT_PRIVATE
        let expected = VPNOnlyService.observation
        if protectionOwnsNetwork && (expected?.road != true || !canStartRoadProfile) {
            showError(tr("Обычный VPN доступен после перехода в дорожный режим."))
            return
        }
        #endif
        switch coreState {
        case .stopped, .failed: break
        default: return
        }
        guard core.binaryExists else {
            showError(tr("Ядро sing-box-lx не установлено. Скачайте его в разделе «Инструменты»."))
            page = .tools
            return
        }
        guard let profile = currentProfile else {
            showError(tr("Сначала добавьте и выберите профиль."))
            page = .profiles
            return
        }
        coreState = .starting
        let snapshot = settings
        do {
            let built = try await buildConfig(profile: profile, settings: snapshot)
            #if LXPILOT_PRIVATE
            guard ConfigBuilder.roadOwner(built.json) == expected?.id,
                  VPNOnlyService.observation == expected else {
                coreState = .stopped
                return
            }
            #endif
            try await core.start(config: built.data, settings: snapshot, version: CoreVersion(coreVersion))
            #if LXPILOT_PRIVATE
            do { try await verifyRoadProfile(built.json) }
            catch { await core.stop(); throw error }
            #endif
            accept(built, settings: snapshot)
            coreState = .running
            startedAt = Date()
            await syncWiFiRouting()   // the core restores its last clash mode from the cache file
            if snapshot.systemProxyEnabled { await applySystemProxy(true) }
            beginMonitoring()   // the first proxy refresh triggers the IP lookup and the latency probe
        } catch {
            #if LXPILOT_PRIVATE
            if expected != nil, VPNOnlyService.observation != expected {
                coreState = .stopped
                return
            }
            #endif
            coreState = .failed(error.localizedDescription)
            report(error)
        }
    }

    private func performStop() async {
        if case .failed = coreState {
            await core.stop()   // a daemon may still be up with a dead core inside
            coreState = .stopped
            return
        }
        guard coreState == .running else { return }
        // The cache file keeps the clash mode: leave a normal one behind for the next start.
        await setWiFiDirect(false)
        guard coreState == .running else { return }
        coreState = .stopping
        endMonitoring()
        await applySystemProxy(false)
        await core.stop()
        forgetRunningConfig()
        coreState = .stopped
    }

    private func performRestart() async {
        if isRunning { await performStop() }
        await performStart()
    }

    private func performReload() async {
        guard isRunning, let profile = currentProfile, let running = runningSettings else { return }
        var next = settings
        // Privilege is fixed for the lifetime of our own process; the service switches TUN by config.
        if !running.useSystemService { next.tunEnabled = running.tunEnabled }
        if running.hotApply, next.runtimeKey == running.runtimeKey {
            do {
                let built = try await buildConfig(profile: profile, settings: next)
                try await core.apply(config: built.data)
                #if LXPILOT_PRIVATE
                do { try await verifyRoadProfile(built.json) }
                catch { await performStop(); throw error }
                #endif
                accept(built, settings: next)
                delays = [:]
                await refreshProxies()
                await refreshMode()
                await syncWiFiRouting()
            } catch {
                // The daemon keeps the core on the previous config, and so do we.
                report(error)
            }
        } else {
            await performRestart()
        }
    }

    /// The core stopped answering or its process exited. With lxd the daemon process usually
    /// outlives its core, so it is stopped explicitly; otherwise the next start would launch a
    /// second daemon on the same port and orphan this one.
    func coreDied(_ message: String) {
        guard coreState == .running else { return }
        endMonitoring()
        forgetRunningConfig()
        coreState = .failed(message)
        showError(message)
        Task {
            // Queued: a start asked for right now must find the old daemon gone.
            await commands.run {
                await self.applySystemProxy(false)
                await self.core.stop()
            }
        }
    }

    /// A config as built for the core, kept apart from `activeConfig` until the core takes it.
    private struct BuiltConfig {
        let data: Data
        let json: JSON
        let hostIPv6: Bool
    }

    private func buildConfig(profile: Profile, settings: AppSettings) async throws -> BuiltConfig {
        guard let text = try? String(contentsOf: profile.fileURL, encoding: .utf8),
              let object = ConfigBuilder.parseJSON(text) else {
            throw AppError(tr("Не удалось прочитать профиль «\(profile.name)» — файл отсутствует или содержит некорректный JSON."))
        }
        let hostIPv6 = hostHasGlobalIPv6()
        let version = await targetCoreVersion(for: settings)
        #if LXPILOT_PRIVATE
        if protectionOwnsNetwork {
            let config = try await buildRoadProfile(object, settings: settings, hostIPv6: hostIPv6, version: version)
            return BuiltConfig(data: try ConfigBuilder.serialize(config), json: config, hostIPv6: hostIPv6)
        }
        #endif
        let config = ConfigBuilder.overlay(object, settings: settings, hostIPv6: hostIPv6, version: version)
        return BuiltConfig(data: try ConfigBuilder.serialize(config), json: config, hostIPv6: hostIPv6)
    }

    /// The core runs this config now. Until then `activeConfig` keeps describing what it really
    /// runs: a config the core refused must not become "the current one".
    private func accept(_ built: BuiltConfig, settings: AppSettings) {
        activeConfig = built.json
        runningSettings = settings
        refreshProfileSnapshot()
        tunHostIPv6 = settings.tunEnabled && settings.manageInbounds ? built.hostIPv6 : nil
    }

    private func forgetRunningConfig() {
        activeConfig = nil
        runningSettings = nil
        startedAt = nil
        refreshProfileSnapshot()
        tunHostIPv6 = nil
    }

    #if DEBUG
    /// The page snapshots show a "running" look without a core.
    func selfTestRunning(config: JSON) { activeConfig = config }
    #endif

    // MARK: - Wi-Fi rules as commands

    /// Queued like any other command: a start or stop in flight finishes first, and the rule
    /// then decides on the settled state with nothing able to slip in between.
    func applyWiFiRule(_ rule: WiFiRule) async {
        await commands.run { await self.performWiFiRule(rule) }
    }

    private func performWiFiRule(_ rule: WiFiRule) async {
        guard !protectionOwnsNetwork else { return }
        let time = Date().shown(date: .omitted, time: .shortened)
        switch rule.action {
        case .disconnect:
            guard isRunning else { return }
            await performStop()
            wifiNote = tr("\(time) — сеть «\(rule.ssid)»: VPN отключён по правилу.")
        case .connect:
            switch coreState {
            case .stopped, .failed: break
            default: return
            }
            guard coreInstalled, currentProfile != nil else { return }
            await performStart()
            wifiNote = isRunning ? tr("\(time) — сеть «\(rule.ssid)»: VPN включён по правилу.")
                                 : tr("\(time) — сеть «\(rule.ssid)»: включить VPN по правилу не удалось.")
        }
    }

    /// `mayStart`: the network or its rule has just changed, so a stopped core is started; a mere
    /// re-check after a hint must not undo a manual stop.
    func applyWiFiRouting(mayStart: Bool) async {
        await commands.run { await self.performWiFiRouting(mayStart: mayStart) }
    }

    private func performWiFiRouting(mayStart: Bool) async {
        guard !protectionOwnsNetwork else { return }
        let rule = wifiRule(for: currentSSID)
        let time = Date().shown(date: .omitted, time: .shortened)
        if let rule, mayStart, !isRunning {
            guard coreInstalled, currentProfile != nil else { return }
            await performStart()   // ends with `syncWiFiRouting`
            guard isRunning else {
                wifiNote = tr("\(time) — сеть «\(rule.ssid)»: запустить VPN по правилу не удалось.")
                return
            }
        } else {
            await syncWiFiRouting()
        }
        guard let rule, isRunning else { return }
        let direct = mode == ConfigBuilder.wifiDirectMode
        switch rule.action {
        case .disconnect:
            wifiNote = direct ? tr("\(time) — сеть «\(rule.ssid)»: все маршруты идут напрямую.")
                              : tr("\(time) — сеть «\(rule.ssid)»: перевести маршруты напрямую не удалось.")
        case .connect:
            wifiNote = tr("\(time) — сеть «\(rule.ssid)»: маршруты идут через VPN.")
        }
    }
}
