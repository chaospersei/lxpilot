import SwiftUI
import Security
import AppKit
import UniformTypeIdentifiers
import LxPilotCore

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    // Persistent
    @Published var settings: AppSettings {
        didSet {
            if settings != oldValue { persistSettings() }
            if settings.selectedProfileID != oldValue.selectedProfileID { refreshProfileSnapshot() }
        }
    }
    @Published var profiles: [Profile] = [] {
        didSet { refreshProfileSnapshot() }
    }
    /// What the Routes page shows of the selected profile; recomputed when the profile, its file
    /// or the running config changes (`refreshProfileSnapshot`).
    @Published private(set) var profileSnapshot = ProfileSnapshot.empty

    // Navigation / messages
    @Published var page: Page = .dashboard {
        didSet { if page == .logs { logStore.flush() } }
    }
    /// The one message shown in the banner at the top of the window; nothing in the app is modal.
    @Published var notice: Notice?
    /// Column sort of the connections table. Kept here, not in the page: a page's own state is
    /// dropped whenever the page or the window goes away.
    @Published var connectionSort: [KeyPathComparator<ConnectionRow>] = []

    // Core
    @Published var coreState: CoreState = .stopped
    @Published var coreVersion = ""
    @Published var coreInstalled = false
    @Published var installing = false
    @Published var serviceStatus: ServiceStatus = .unknown(-1)
    @Published var serviceStatusText = ""
    @Published var serviceBusy = false
    @Published var installStatus = ""
    @Published var startedAt: Date?

    // Live data
    @Published var groups: [ProxyGroup] = []
    @Published var proxyTypes: [String: String] = [:]
    @Published var delays: [String: Int] = [:]
    @Published var testingGroups: Set<String> = []
    let live = LiveStats()
    let logStore = LogStore()
    /// False while the main window is closed, minimised or fully covered: the page content is not
    /// built at all then, and the poll skips what only the window would show.
    @Published var windowVisible = true
    /// The status item popover is open: it needs the connection list and a one-second poll.
    var popoverVisible = false
    @Published var mode = ""
    @Published var modeList: [String] = []
    @Published var ipInfo: IPInfo?
    @Published var ipLoading = false
    @Published var proxyProbe: ProxyChecker.Result?

    // Wi-Fi rules
    @Published var currentSSID: String?
    /// The last thing a Wi-Fi rule did, with the time: shown on the "Сети" page.
    @Published var wifiNote: String?
    /// The Mac is on Wi-Fi but the network's name could not be had; lookups go on.
    @Published var wifiUnknown = false
    @Published var knownNetworks: [String] = []
    @Published var probing = false
    /// The config the running core was given (profile + overlay), for node details the Clash API lacks.
    @Published private(set) var activeConfig: JSON?
    var probedNode: String?
    var autoTestedGroups: Set<String> = []
    var routingApplyTask: Task<Void, Never>?

    let core: CoreManager

    var runningSettings: AppSettings?
    /// Every command to the core goes through here, one at a time. `start`, `stop`, `restart`,
    /// `reload` and the Wi-Fi rules queue themselves; the `perform…` methods are what runs inside
    /// a queued job and must never be called from outside one, nor call the queued forms.
    private let commands = SerialQueue()
    var pollTask: Task<Void, Never>?
    var logTask: Task<Void, Never>?
    var pollFailures = 0
    var traffic = TrafficMeter()
    var ipv6Follower = IPv6Follower()
    var logFlushScheduled = false
    var nextProxyRefresh = Date.distantPast
    var nextResourceSample = Date.distantPast
    var nextProbe = Date.distantFuture
    private var bootstrapped = false
    private let wifi = WiFiMonitor()
    var wifiTask: Task<Void, Never>?
    /// Which network the Mac is on and whether that can be trusted. It decides; this class looks
    /// the name up, keeps the timers and acts on the core. `currentSSID` and `wifiUnknown` are
    /// its published copies for the views.
    var wifiTracker = WiFiTracker() {
        didSet {
            if wifiTracker.currentSSID != currentSSID { currentSSID = wifiTracker.currentSSID }
            if wifiTracker.unknown != wifiUnknown { wifiUnknown = wifiTracker.unknown }
        }
    }
    var wifiRetryTask: Task<Void, Never>?
    /// What the running TUN config assumed about the Mac's own IPv6; nil without TUN.
    var tunHostIPv6: Bool?

    static let proxyDirtyKey = "systemProxyDirty"

    private init() {
        core = CoreManager()
        settings = AppState.loadSettings()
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
    var isRunning: Bool { coreState == .running }
    var isBusy: Bool { coreState == .starting || coreState == .stopping }

    /// The menu bar blinks red while this holds: the last start failed (or the core died), or the
    /// core runs but the latency probe through it cannot reach the test URL.
    var connectionFault: String? {
        if case .failed(let message) = coreState { return message }
        guard isRunning, let probe = proxyProbe, let error = probe.error else { return nil }
        return "Проверка соединения не прошла: \(error)"
    }
    var currentProfile: Profile? { profiles.first { $0.id == settings.selectedProfileID } }
    var needsRestart: Bool {
        guard isRunning, let running = runningSettings else { return false }
        return running.runtimeKey != settings.runtimeKey
    }
    var clash: ClashAPI {
        let source = runningSettings ?? settings
        return ClashAPI(port: source.clashPort, secret: source.clashSecret)
    }
    var lxd: LxdClient? {
        let source = runningSettings ?? settings
        if source.useSystemService {
            guard source.servicePaired, let identity = serviceIdentity(password: source.servicePassword) else { return nil }
            return LxdClient(address: source.serviceAddress, fingerprint: source.serviceFingerprint, identity: identity)
        }
        guard source.engine == .lxd else { return nil }
        return LxdClient(port: source.lxdPort, secret: source.lxdSecret)
    }
    var cachedIdentity: (password: String, identity: SecIdentity)?
    private func serviceIdentity(password: String) -> SecIdentity? {
        if let cachedIdentity, cachedIdentity.password == password { return cachedIdentity.identity }
        guard let loaded = try? ClientIdentity.load(password: password) else { return nil }
        cachedIdentity = (password, loaded.identity)
        return loaded.identity
    }

    var currentNode: CurrentNode? {
        guard isRunning, let config = activeConfig else { return nil }
        guard let tag = ConfigBuilder.resolveExit(config, next: { tag in groups.first { $0.name == tag }?.now }) else { return nil }
        return ConfigBuilder.nodeInfo(config, tag: tag, fallbackType: proxyTypes[tag])
    }

    /// Stopped: the node the next start would use, from the profile and the current settings
    /// (groups by their `default`; the core's remembered selection is unknown until it runs).
    var plannedNode: CurrentNode? {
        guard !isRunning, let profile = currentProfile else { return nil }
        let key = "\(profile.id)|\(profile.updatedAt.timeIntervalSince1970)|\(settings.autoSelector)|\(settings.manageInbounds)"
        if let cached = plannedCache, cached.key == key { return cached.node }
        var node: CurrentNode?
        if let stored = storedProfileConfig {
            let config = ConfigBuilder.overlay(stored, settings: settings)
            node = ConfigBuilder.plannedExit(config).map { ConfigBuilder.nodeInfo(config, tag: $0) }
        }
        plannedCache = (key, node)
        return node
    }
    private var plannedCache: (key: String, node: CurrentNode?)?

    /// Tags whose traffic does not go through a proxy: direct, block and DNS outbounds of the running config.
    var nonProxyOutboundTags: Set<String> {
        guard let config = activeConfig else { return [] }
        let types: Set<String> = ["direct", "block", "dns"]
        return Set(ConfigBuilder.outboundsAndEndpoints(config)
            .filter { types.contains(($0["type"] as? String) ?? "") }
            .compactMap { $0["tag"] as? String })
    }

    // MARK: - Messages

    func showError(_ text: String) {
        notice = Notice(text: text, kind: .error)
    }

    /// Good news needs no click to go away; a longer text stays longer.
    func showInfo(_ text: String) {
        let shown = Notice(text: text, kind: .info)
        notice = shown
        let seconds = 6 + UInt64(text.count / 20)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            if self?.notice?.id == shown.id { self?.notice = nil }
        }
    }

    /// A cancelled request is somebody changing their mind, not a failure to report.
    func report(_ error: Error) {
        if error is CancellationError { return }
        if (error as? URLError)?.code == .cancelled { return }
        showError(error.localizedDescription)
    }

    func dismissNotice() {
        notice = nil
    }

    // MARK: - Launch / quit

    func bootstrap() async {
        guard !bootstrapped else { return }
        bootstrapped = true
        await refreshVersion()
        await refreshServiceStatus()
        #if DEBUG
        // The self-tests drive the app themselves: no auto-connect, no Wi-Fi rules, no proxy cleanup.
        let environment = ProcessInfo.processInfo.environment
        if environment["LXPILOT_SELFTEST_WINDOW"] == "1" || environment["LXPILOT_SELFTEST_CORE"] == "1"
            || environment["LXPILOT_SELFTEST_PAGES"] != nil { return }
        #endif
        // The path monitor reports once as it starts; with the router known that is not a change.
        wifiTracker = WiFiTracker(router: WiFiMonitor.routerFingerprint)
        wifi.start { [weak self] in self?.wifiHint() }
        // With rules present the network decides before auto-connect does: a "disconnect" network
        // must not see the VPN come up first. Without rules the lookup runs on the side.
        var rule: WiFiRule?
        let routing = settings.wifiMode == .routing
        if wifiRulesActive {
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
        guard coreInstalled, currentProfile != nil else { return }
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
        let keep = isRunning && settings.keepVPNOnQuit && core.viaService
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
        await commands.run { await self.performStart() }
    }

    func stop() async {
        await commands.run { await self.performStop() }
    }

    func restart() async {
        await commands.run { await self.performRestart() }
    }

    /// Pushes the current profile + settings to a running core. Asked for in bursts (the routing
    /// editor, the Wi-Fi mode, IPv6 coming and going): requests still waiting become one reload.
    func reload() async {
        await commands.runCoalesced("reload") { await self.performReload() }
    }

    private func performStart() async {
        switch coreState {
        case .stopped, .failed: break
        default: return
        }
        guard core.binaryExists else {
            showError("Ядро sing-box-lx не установлено. Скачайте его в разделе «Инструменты».")
            page = .tools
            return
        }
        guard let profile = currentProfile else {
            showError("Сначала добавьте и выберите профиль.")
            page = .profiles
            return
        }
        coreState = .starting
        let snapshot = settings
        do {
            let built = try buildConfig(profile: profile, settings: snapshot)
            try await core.start(config: built.data, settings: snapshot)
            accept(built, settings: snapshot)
            coreState = .running
            startedAt = Date()
            await syncWiFiRouting()   // the core restores its last clash mode from the cache file
            if snapshot.systemProxyEnabled { await applySystemProxy(true) }
            beginMonitoring()   // the first proxy refresh triggers the IP lookup and the latency probe
        } catch {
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
                let built = try buildConfig(profile: profile, settings: next)
                try await core.apply(config: built.data)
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

    private func buildConfig(profile: Profile, settings: AppSettings) throws -> BuiltConfig {
        guard let text = try? String(contentsOf: profile.fileURL, encoding: .utf8),
              let object = ConfigBuilder.parseJSON(text) else {
            throw AppError("Не удалось прочитать профиль «\(profile.name)» — файл отсутствует или содержит некорректный JSON.")
        }
        let hostIPv6 = hostHasGlobalIPv6()
        let config = ConfigBuilder.overlay(object, settings: settings, hostIPv6: hostIPv6)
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
        refreshProfileSnapshot()
        tunHostIPv6 = nil
    }

    // MARK: - Wi-Fi rules as commands

    /// Queued like any other command: a start or stop in flight finishes first, and the rule
    /// then decides on the settled state with nothing able to slip in between.
    func applyWiFiRule(_ rule: WiFiRule) async {
        await commands.run { await self.performWiFiRule(rule) }
    }

    private func performWiFiRule(_ rule: WiFiRule) async {
        let time = Date().formatted(date: .omitted, time: .shortened)
        switch rule.action {
        case .disconnect:
            guard isRunning else { return }
            await performStop()
            wifiNote = "\(time) — сеть «\(rule.ssid)»: VPN отключён по правилу."
        case .connect:
            switch coreState {
            case .stopped, .failed: break
            default: return
            }
            guard coreInstalled, currentProfile != nil else { return }
            await performStart()
            wifiNote = isRunning ? "\(time) — сеть «\(rule.ssid)»: VPN включён по правилу."
                                 : "\(time) — сеть «\(rule.ssid)»: включить VPN по правилу не удалось."
        }
    }

    /// `mayStart`: the network or its rule has just changed, so a stopped core is started; a mere
    /// re-check after a hint must not undo a manual stop.
    func applyWiFiRouting(mayStart: Bool) async {
        await commands.run { await self.performWiFiRouting(mayStart: mayStart) }
    }

    private func performWiFiRouting(mayStart: Bool) async {
        let rule = wifiRule(for: currentSSID)
        let time = Date().formatted(date: .omitted, time: .shortened)
        if let rule, mayStart, !isRunning {
            guard coreInstalled, currentProfile != nil else { return }
            await performStart()   // ends with `syncWiFiRouting`
            guard isRunning else {
                wifiNote = "\(time) — сеть «\(rule.ssid)»: запустить VPN по правилу не удалось."
                return
            }
        } else {
            await syncWiFiRouting()
        }
        guard let rule, isRunning else { return }
        let direct = mode == ConfigBuilder.wifiDirectMode
        switch rule.action {
        case .disconnect:
            wifiNote = direct ? "\(time) — сеть «\(rule.ssid)»: все маршруты идут напрямую."
                              : "\(time) — сеть «\(rule.ssid)»: перевести маршруты напрямую не удалось."
        case .connect:
            wifiNote = "\(time) — сеть «\(rule.ssid)»: маршруты идут через VPN."
        }
    }
}
