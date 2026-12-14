#if DEBUG
import SwiftUI
import AppKit
import LxPilotCore

// Checks that need a real window or a real core and so cannot live in the test target.
// `LXPILOT_SELFTEST_WINDOW=1 swift run` — the window; `LXPILOT_SELFTEST_CORE=1` with
// `LXPILOT_HOME=<empty folder holding bin/sing-box>` — the core lifecycle. The results go to the log.
extension AppDelegate {
    /// Starts, reloads and stops a real core through `AppState`, the way the UI would, on ports and
    /// in a folder of its own. Refuses to run against the real application data.
    func selfTestCore() {
        Task { @MainActor in
            let state = AppState.shared
            @MainActor func log(_ text: String) { NSLog("selftest-core: %@", text) }
            @MainActor func finish(_ code: Int32) async -> Never {
                await state.stop()
                state.shutdownSync()
                exit(code)
            }
            guard let home = ProcessInfo.processInfo.environment["LXPILOT_HOME"], !home.isEmpty,
                  !UserDefaults.standard.bool(forKey: AppState.proxyDirtyKey), state.coreInstalled else {
                log("refused: needs LXPILOT_HOME with bin/sing-box in it and no system proxy left set by this build")
                exit(2)
            }
            // Nothing here may reach the machine's own setup: no system proxy, no TUN, no service.
            state.settings.systemProxyEnabled = false
            state.settings.tunEnabled = false
            state.settings.useSystemService = false
            state.settings.engine = .lxd
            // The page snapshot fixture can leave a fictitious remote rule set in the test home.
            state.settings.routing = RoutingConfig()
            state.settings.appRules = []
            state.settings.wifiRules = []
            state.settings.wifiDefault = nil
            state.settings.clashPort = 29090
            state.settings.mixedPort = 27890
            state.settings.lxdPort = 29191
            let config = #"{"outbounds":[{"type":"direct","tag":"direct-out"},{"type":"selector","tag":"proxy","outbounds":["direct-out"]}],"route":{"rules":[{"action":"sniff"}],"final":"proxy"}}"#
            if state.profiles.isEmpty {
                do { try await state.addProfile(name: "selftest", url: nil, text: config) } catch { log("profile: \(error.localizedDescription)"); exit(2) }
            }
            guard let profile = state.currentProfile ?? state.profiles.first else { log("no profile"); exit(2) }
            if state.currentProfile == nil { await state.selectProfile(profile) }
            try? config.write(to: profile.fileURL, atomically: true, encoding: .utf8)

            // A reference type: a captured local `var` counted in a nested function was taken by the
            // compiler for a constant, and the summary below for unreachable.
            final class Tally { var failures = 0 }
            let tally = Tally()
            @MainActor func check(_ what: String, _ ok: Bool, _ detail: String = "") {
                if !ok { tally.failures += 1 }
                log("\(ok ? "ok  " : "FAIL") \(what)\(detail.isEmpty ? "" : " — " + detail)")
            }
            @MainActor func coreStarts() -> Int {
                let text = (try? String(contentsOf: Paths.lxdLog(root: false), encoding: .utf8)) ?? ""
                return text.components(separatedBy: "sing-box started").count - 1
            }
            @MainActor func activeText() -> String {
                state.activeConfig.flatMap { try? ConfigBuilder.serialize($0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
            }
            // Swift 6 traps a main-actor closure that the system calls from another thread, and no
            // compiler check sees it coming. The monitor's link watcher fires on a queue of its own
            // after five seconds: surviving it is the check.
            let monitor = WiFiMonitor()
            monitor.start { }
            try? await Task.sleep(nanoseconds: 6_500_000_000)
            check("Wi-Fi monitor's off-main handlers do not trap", true)
            _ = monitor

            // What the views rely on since the move to Observation: a reader of the settings is not
            // woken by the per-second numbers, a reader of the numbers is.
            final class Flag: @unchecked Sendable { var raised = false }
            let settingsReader = Flag(), speedReader = Flag()
            withObservationTracking { _ = state.settings.routing } onChange: { settingsReader.raised = true }
            withObservationTracking { _ = state.live.upSpeed } onChange: { speedReader.raised = true }
            state.live.upSpeed += 1
            state.live.connections = []
            state.delays = ["x": 1]
            check("traffic does not wake a reader of the settings", !settingsReader.raised && speedReader.raised)
            state.settings.routing.replaceProfileRules.toggle()
            state.settings.routing.replaceProfileRules.toggle()
            check("a settings change does", settingsReader.raised)

            // The status item draws from the same observation: speed shown — it follows the numbers;
            // icon only — the numbers do not concern it.
            state.settings.menuBarStyle = .speed
            try? await Task.sleep(nanoseconds: 200_000_000)
            let speedImage = statusItem?.drawnImage
            state.live.downSpeed = 5_000_000
            try? await Task.sleep(nanoseconds: 200_000_000)
            check("status item redraws when the speed it shows changes", statusItem?.drawnImage != speedImage)
            state.settings.menuBarStyle = .icon
            try? await Task.sleep(nanoseconds: 200_000_000)
            let iconImage = statusItem?.drawnImage
            state.live.downSpeed = 9_000_000
            try? await Task.sleep(nanoseconds: 200_000_000)
            check("icon-only status item ignores the traffic", statusItem?.drawnImage == iconImage && iconImage != speedImage)
            state.live.reset()

            let before = coreStarts()

            await state.start()
            check("start", state.isRunning, "\(state.coreState)")
            check("active config is set after an accepted start", state.activeConfig != nil)
            // The stop button counts from here. It used to be wiped by the monitoring that starts next.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            check("start time is kept while the core runs", state.startedAt.map { Date().timeIntervalSince($0) < 30 } ?? false)
            check("one core start", coreStarts() - before == 1, "\(coreStarts() - before)")
            guard state.isRunning else { await finish(1) }

            // A burst of reload requests: the editor, the Wi-Fi mode and the IPv6 watcher all at once.
            let afterStart = coreStarts()
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<6 { group.addTask { await state.reload() } }
            }
            let burst = coreStarts() - afterStart
            check("six reload requests at once make one or two reloads", (1...2).contains(burst), "\(burst) core starts")
            check("still running after the burst", state.isRunning)

            // A config the core refuses: it keeps running the old one, and so must we.
            let good = activeText()
            let broken = config.replacingOccurrences(of: #"{"action":"sniff"}"#, with: #"{"action":"sniff"},{"domain":["example.org"],"outbound":"no-such-outbound"}"#)
            try? broken.write(to: profile.fileURL, atomically: true, encoding: .utf8)
            state.notice = nil
            let beforeRefusal = coreStarts()
            await state.reload()
            check("refused config is reported", state.notice?.kind == .error, state.notice?.text.prefix(80).description ?? "no notice")
            check("refused config does not become the active one", activeText() == good && !activeText().contains("no-such-outbound"))
            check("core untouched by the refusal", state.isRunning && coreStarts() == beforeRefusal)
            try? config.write(to: profile.fileURL, atomically: true, encoding: .utf8)
            state.notice = nil
            await state.reload()
            check("good config applies again", state.isRunning && state.notice == nil)

            // A setting that needs a restart: the reload turns into stop + start.
            state.settings.mixedPort = 27891
            await state.reload()
            check("restart on a changed port", state.isRunning && Ports.inUse(27891) && !Ports.inUse(27890) && state.startedAt != nil)

            // Stop asked for while a reload is still on its way.
            let racing = Task { await state.reload() }
            await state.stop()
            await racing.value
            check("stop wins over a reload queued before it", state.coreState == .stopped, "\(state.coreState)")
            check("nothing is called active after stop", state.activeConfig == nil && state.startedAt == nil)
            check("ports are free", !Ports.inUse(29090) && !Ports.inUse(27891) && !Ports.inUse(29191))

            await state.start()
            check("starts again", state.isRunning)
            await state.toggle()
            check("toggle stops", state.coreState == .stopped)

            if ProcessInfo.processInfo.environment["LXPILOT_SELFTEST_EXPECT_FAILURE"] == "1" { check("a failed check is counted", false) }
            log(tally.failures == 0 ? "ALL PASSED" : "\(tally.failures) FAILED")
            await finish(tally.failures == 0 ? 0 : 1)
        }
    }

    /// `LXPILOT_SELFTEST_SERVICE=<invite>` with `LXPILOT_HOME`: the service's self-update as the
    /// app drives it, against a daemon of the tester's own (TLS, a fresh `lxd client add` invite)
    /// whose `update` command is a script that restarts that daemon. The script takes the outcome
    /// to play from the file named in `LXPILOT_SELFTEST_SERVICE_MODE`. Never the system service.
    func selfTestService(invite text: String) {
        Task { @MainActor in
            let state = AppState.shared
            let environment = ProcessInfo.processInfo.environment
            @MainActor func log(_ text: String) { NSLog("selftest-service: %@", text) }
            guard let home = environment["LXPILOT_HOME"], !home.isEmpty, state.coreInstalled,
                  let invite = ServiceInvite.parse(text), let modeFile = environment["LXPILOT_SELFTEST_SERVICE_MODE"] else {
                log("refused: needs LXPILOT_HOME with bin/sing-box, an invite and LXPILOT_SELFTEST_SERVICE_MODE")
                exit(2)
            }
            final class Tally { var failures = 0 }
            let tally = Tally()
            @MainActor func check(_ what: String, _ ok: Bool, _ detail: String = "") {
                if !ok { tally.failures += 1 }
                log("\(ok ? "ok  " : "FAIL") \(what)\(detail.isEmpty ? "" : " — " + detail)")
            }
            @MainActor func update(_ mode: String) async -> Notice? {
                try? mode.write(toFile: modeFile, atomically: true, encoding: .utf8)
                state.notice = nil
                await state.updateServiceCore()
                return state.notice
            }
            state.settings.systemProxyEnabled = false
            state.settings.tunEnabled = false
            state.settings.keepVPNOnQuit = false
            state.settings.wifiRules = []
            state.settings.wifiDefault = nil
            state.settings.clashPort = 29090
            state.settings.mixedPort = 27890
            let config = #"{"outbounds":[{"type":"direct","tag":"direct-out"},{"type":"selector","tag":"proxy","outbounds":["direct-out"]}],"route":{"rules":[{"action":"sniff"}],"final":"proxy"}}"#
            if state.profiles.isEmpty {
                do { try await state.addProfile(name: "selftest", url: nil, text: config) } catch { log("profile: \(error.localizedDescription)"); exit(2) }
            }
            do { try await state.completePairing(invite) } catch { log("pairing: \(error.localizedDescription)"); exit(2) }
            await state.refreshServiceStatus()
            check("the service reports its core and the update command", !state.serviceCoreVersion.isEmpty && state.serviceCanUpdate, state.serviceCoreVersion)

            await state.start()
            check("core runs in the service", state.isRunning && state.runningSettings?.useSystemService == true, "\(state.coreState)")
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            let pid = try? await state.serviceClient?.info().pid

            var daemon = ""
            var notice = await update("ok")
            let newPid = try? await state.serviceClient?.info().pid
            check("the daemon really restarted", pid != nil && newPid != nil && pid != newPid, "\(pid ?? 0) → \(newPid ?? 0)")
            check("update with the core running: reported as done", notice?.kind == .info, notice?.text ?? "no notice")
            check("the core is ours again without a restart of our own", state.isRunning && state.startedAt != nil && !state.serviceBusy, "\(state.coreState)")
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            check("monitoring goes on after the update", state.isRunning && !state.groups.isEmpty && state.connectionFault == nil, state.connectionFault ?? "")

            notice = await update("rollback")
            check("rolled-back update is an error with the updater's words", notice?.kind == .error && notice?.text.contains("rolled back") == true, notice?.text ?? "no notice")
            check("the core still runs after a rollback", state.isRunning)

            notice = await update("nothing")
            check("failed update is an error", notice?.kind == .error && notice?.text.contains("download failed") == true, notice?.text ?? "no notice")

            notice = await update("stopcore")
            daemon = (try? await state.serviceClient?.status())?.state ?? "?"
            check("a core the update left stopped is started again", state.isRunning && state.activeConfig != nil && daemon == "started", "\(state.coreState), daemon \(daemon)")
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            check("and is monitored", state.isRunning && !state.groups.isEmpty)

            await state.stop()
            notice = await update("ok")
            daemon = (try? await state.serviceClient?.status())?.state ?? "?"
            check("update with the core stopped leaves it stopped", state.coreState == .stopped && notice?.kind == .info && daemon == "idle", "\(state.coreState), daemon \(daemon), \(notice?.text ?? "")")
            // A service installed with `--run` brings its core up on every restart.
            notice = await update("revive")
            daemon = (try? await state.serviceClient?.status())?.state ?? "?"
            check("a core the restart revived is stopped again", state.coreState == .stopped && daemon == "idle", "\(state.coreState), daemon \(daemon)")

            log(tally.failures == 0 ? "ALL PASSED" : "\(tally.failures) FAILED")
            await state.stop()
            state.shutdownSync()
            exit(tally.failures == 0 ? 0 : 1)
        }
    }

    /// `LXPILOT_SELFTEST_PAGES=<folder>` with `LXPILOT_HOME`: draws every page with the same sample
    /// data into PNG files, for comparing the interface before and after a change that should
    /// not alter it. The pages are drawn in a plain window: the main one's glass does not come
    /// out of `cacheDisplay`.
    func selfTestPages(into folder: String) {
        Task { @MainActor in
            let state = AppState.shared
            guard let home = ProcessInfo.processInfo.environment["LXPILOT_HOME"], !home.isEmpty else {
                NSLog("selftest-pages: refused, needs LXPILOT_HOME")
                exit(2)
            }
            NSApp.appearance = NSAppearance(named: .aqua)
            // Ports nobody listens on: whatever a page asks the core must not reach a real one.
            state.settings.clashPort = 29090
            state.settings.mixedPort = 27890
            state.settings.lxdPort = 29191
            state.settings.systemProxyEnabled = false
            state.settings.useSystemService = false
            state.settings.accent = .indigo
            state.settings.bypassDomains = ["localhost", "*.local", "10.0.0.0/8"]
            state.settings.appRules = [AppRule(name: "Safari", path: "/Applications/Safari.app", mode: .direct),
                                       AppRule(name: "curl", path: "/usr/bin/curl", mode: .proxy)]
            state.settings.wifiRules = [WiFiRule(ssid: "Home", action: .disconnect)]
            #if LXPILOT_PRIVATE
            state.settings.wifiDefault = .connect
            state.settings.wifiRules[0].lxWrtHome = true
            state.wifiUnknown = true
            #endif
            var routing = RoutingConfig()
            routing.scenarios[0].rules = [RouteRule(match: .domainSuffix, values: ["example.org", "example.net"], target: .direct),
                                          RouteRule(match: .ruleSet, values: ["geoip-ru"], target: .direct),
                                          RouteRule(match: .port, values: ["25", "465"], target: .block)]
            routing.scenarios.append(RouteScenario(name: "Работа", rules: [RouteRule(match: .domainKeyword, values: ["corp"], target: .proxy)], fallback: .direct))
            routing.ruleSets = [RuleSetSource(tag: "ads", url: "https://example.org/ads.srs")]
            routing.tunExclude = TunExclusions(ruleSets: ["geoip-ru"], addresses: ["100.64.0.0/10", "8.8.8.8/32"])
            state.settings.routing = routing
            let profile = #"{"outbounds":[{"type":"vless","tag":"node-1","server":"example.org","server_port":443,"uuid":"11111111-2222-3333-4444-555555555555","tls":{"enabled":true}},{"type":"trojan","tag":"node-2","server":"example.net","server_port":443,"password":"x"},{"type":"selector","tag":"proxy","outbounds":["node-1","node-2"]},{"type":"direct","tag":"direct-out"}],"route":{"rules":[{"action":"sniff"},{"protocol":"dns","action":"hijack-dns"},{"ip_is_private":true,"outbound":"direct-out"},{"rule_set":["geoip-ru"],"outbound":"direct-out"},{"domain_suffix":["example.com"],"outbound":"proxy"}],"final":"proxy","rule_set":[{"tag":"geoip-ru","type":"remote","format":"binary","url":"https://example.org/geoip-ru.srs"}]}}"#
            if state.profiles.isEmpty { try? await state.addProfile(name: "Образец", url: nil, text: profile) }
            if state.currentProfile == nil, let first = state.profiles.first { state.settings.selectedProfileID = first.id }

            // A "running" look without a core: nothing polls, the pages only read these.
            let connections = #"[{"id":"c1","metadata":{"network":"tcp","type":"tun/tun-in","sourceIP":"172.19.0.1","sourcePort":"50123","destinationIP":"203.0.113.5","destinationPort":"443","host":"www.example.org","processPath":"/Applications/Safari.app/Contents/MacOS/Safari"},"upload":912000,"download":48300000,"chains":["node-1","proxy"],"rule":"final","rulePayload":""},{"id":"c2","metadata":{"network":"udp","type":"tun/tun-in","sourceIP":"172.19.0.1","sourcePort":"50124","destinationIP":"192.0.2.9","destinationPort":"443","host":"","processPath":"/usr/bin/curl"},"upload":640,"download":2100,"chains":["direct-out"],"rule":"rule_set","rulePayload":"geoip-ru"},{"id":"c3","metadata":{"network":"tcp","type":"mixed/mixed-in","sourceIP":"127.0.0.1","sourcePort":"50125","destinationIP":"2001:db8::8a","destinationPort":"8443","host":"","processPath":""},"upload":14000,"download":9000,"chains":["node-2","proxy"],"rule":"final","rulePayload":""}]"#
            state.live.connections = (try? JSONDecoder().decode([ClashConnection].self, from: Data(connections.utf8))) ?? []
            state.live.connectionCount = state.live.connections.count
            state.live.connectionRates = ["c1": 1_840_000, "c2": 300]
            state.live.upSpeed = 31_000
            state.live.downSpeed = 1_840_000
            state.live.upTotal = 926_640
            state.live.downTotal = 48_311_100
            state.groups = [ProxyGroup(name: "proxy", type: "Selector", now: "node-1", all: ["node-1", "node-2"]),
                            ProxyGroup(name: "reserve", type: "URLTest", now: "node-1", all: ["node-1", "node-2"])]
            state.proxyTypes = ["node-1": "VLESS", "node-2": "Trojan", "proxy": "Selector", "reserve": "URLTest"]
            // The mode of a `urltest` group is read from the running config.
            state.selfTestRunning(config: ["outbounds": [["type": "urltest", "tag": "reserve", "mode": "failover"] as JSON]])
            // A paired service: the row with its core shows on the Tools page (nothing answers here).
            state.settings.serviceAddress = "127.0.0.1:1"
            state.settings.serviceFingerprint = String(repeating: "0", count: 64)
            state.delays = ["node-1": 142, "node-2": 380]
            state.mode = "Rule"
            state.modeList = ["Rule", "Работа"]
            state.logStore.append(level: "info", text: "inbound/mixed[mixed-in]: tcp server started at 127.0.0.1:27890")
            state.logStore.append(level: "warn", text: "dns: exchange failed for example.org. IN A: context deadline exceeded")
            state.logStore.append(level: "error", text: "connection: open connection to 203.0.113.5:443 using outbound/vless[node-1]: i/o timeout")
            state.logStore.flush()

            @MainActor func pageView(_ page: Page) -> AnyView {
                switch page {
                case .dashboard: return AnyView(DashboardView())
                case .proxies: return AnyView(ProxiesView())
                case .routes: return AnyView(RoutesView())
                case .apps: return AnyView(AppsView())
                case .networks: return AnyView(NetworksView())
                case .profiles: return AnyView(ProfilesView())
                case .connections: return AnyView(ConnectionsView())
                case .logs: return AnyView(LogsView())
                case .tools: return AnyView(ToolsView())
                }
            }
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let size = NSSize(width: 958, height: 720)
            for running in [false, true] {
                state.coreState = running ? .running : .stopped
                #if LXPILOT_PRIVATE
                state.protection = running ? nil : .init(id: "1234567890abcdef", phase: .home, automatic: true)
                #endif
                for page in Page.allCases {
                    // Stopped and running differ only where a page shows what the core reports.
                    if running, ![Page.dashboard, .proxies, .connections, .logs].contains(page) { continue }
                    state.page = page
                    let content = pageView(page)
                        .environment(state)
                        .environment(state.live)
                        .environment(state.logStore)
                        .tint(state.accent)
                        .frame(width: size.width, height: size.height)
                        .background(Color(nsColor: .windowBackgroundColor))
                    let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -6000, y: -6000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    let host = NSHostingView(rootView: content)
                    window.contentView = host
                    window.orderBack(nil)
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        let name = "\(page.rawValue)\(running ? "-running" : "").png"
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
                    }
                    #if LXPILOT_PRIVATE
                    if page == .routes {
                        guard let main = MainWindow.window else { exit(1) }
                        await checkVPNOnlySheet(in: main)
                    }
                    #endif
                    window.close()
                }
            }
            // Outside the pages: the widest labels of a translation show up here first. The rail
            // itself is glass and does not draw into a snapshot, its buttons do.
            let extras: [(String, NSSize, AnyView)] = [
                ("rail", NSSize(width: 96, height: 560), AnyView(VStack(spacing: 4) { ForEach(Page.allCases) { RailButton(page: $0) } })),
                ("popover", NSSize(width: 400, height: 640), AnyView(StatusPopoverView().frame(maxHeight: .infinity, alignment: .top))),
            ]
            #if LXPILOT_PRIVATE
            var shots = extras
            if let policy = try? VPNOnlyPolicy(domains: ["example.org"], addresses: ["192.0.2.10"]) {
                shots.append(("vpn-import", NSSize(width: 530, height: 410), AnyView(VPNOnlyImportView(local: policy) { _ in })))
                shots.append(("vpn-home", NSSize(width: 540, height: 430), AnyView(VPNOnlyHomeView(policy: policy))))
                shots.append(("vpn-only", NSSize(width: 550, height: 555), AnyView(VPNOnlyEditor(policy: policy))))
            }
            if let domains = try? VPNOnlyPolicy(domains: ["example.org"]) {
                shots.append(("vpn-auto", NSSize(width: 575, height: 535), AnyView(VPNOnlyHomeView(policy: domains, starting: true))))
            }
            #else
            let shots = extras
            #endif
            for (name, size, view) in shots {
                let content = view
                    .environment(state)
                    .environment(state.live)
                    .environment(state.logStore)
                    .tint(state.accent)
                    .frame(width: size.width, height: size.height)
                    .background(Color(nsColor: .windowBackgroundColor))
                let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -6000, y: -6000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: content)
                window.contentView = host
                window.orderBack(nil)
                try? await Task.sleep(nanoseconds: 900_000_000)
                if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
                }
                window.close()
            }
            state.coreState = .stopped

            // Switching the language while running: the strings, the store and the key macOS reads.
            if ProcessInfo.processInfo.environment["LXPILOT_LANG"] == nil {
                let before = state.settings.language
                var failed: [String] = []
                for language in AppLanguage.allCases {
                    state.setLanguage(language)
                    let expected = ["ru": "Отмена", "en": "Cancel", "fr": "Annuler"][language.rawValue]   // l10n: fixed
                    if tr("Отмена") != expected || state.language != language || Page.tools.title != tr("Инструменты") {
                        failed.append("strings did not follow \(language.rawValue)")
                    }
                    if UserDefaults.standard.stringArray(forKey: "AppleLanguages") != [language.rawValue] {
                        failed.append("the system key did not follow \(language.rawValue)")
                    }
                }
                state.setLanguage(nil)
                if state.language != AppLanguage.preferred(from: Locale.preferredLanguages) { failed.append("the system language was not taken back") }
                if UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName)?["AppleLanguages"] != nil {
                    failed.append("the system key was left behind")
                }
                state.setLanguage(before)
                if before == nil { UserDefaults.standard.removeObject(forKey: "AppleLanguages") }
                NSLog("selftest-pages: language switch %@", failed.isEmpty ? "ok" : failed.joined(separator: "; "))
                if !failed.isEmpty { exit(1) }
            }
            NSLog("selftest-pages: done")
            exit(0)
        }
    }

    /// `LXPILOT_SELFTEST_WINDOW=1`: close the window the way the red button does, then bring it back.
    func selfTestWindow() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let window = MainWindow.window
            NSLog("selftest: window=%@ delegate=%@", window.map { "\($0)" } ?? "nil", window?.delegate.map { "\(type(of: $0))" } ?? "nil")
            window?.performClose(nil)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            NSLog("selftest: after close — still in NSApp.windows=%d visible=%d windowVisible=%d",
                  window.map { NSApp.windows.contains($0) } ?? false, window?.isVisible ?? false, AppState.shared.windowVisible)
            MainWindow.toggle()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            NSLog("selftest: after toggle — visible=%d key=%d windowVisible=%d policy=%d",
                  window?.isVisible ?? false, window?.isKeyWindow ?? false, AppState.shared.windowVisible, NSApp.activationPolicy().rawValue)
            // A click on the status item while the window is up: must hide and stay hidden.
            NSApp.deactivate()
            try? await Task.sleep(nanoseconds: 500_000_000)
            MainWindow.toggle()
            MainWindow.toggle()   // the spurious second call a click used to produce
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            NSLog("selftest: after inactive-app toggle pair — visible=%d (expected 1: hide, then the second call brings it back; the debounce lives in the click handler)", window?.isVisible ?? false)
            statusItem?.simulateClick()
            statusItem?.simulateClick()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            NSLog("selftest: after two status-item clicks within 0.3 s — visible=%d (expected 0)", window?.isVisible ?? false)
            MainWindow.show()
            try? await Task.sleep(nanoseconds: 500_000_000)
            @MainActor func frames() -> String {
                guard let window, let close = window.standardWindowButton(.closeButton), let zoom = window.standardWindowButton(.zoomButton),
                      let titlebar = close.superview, let container = titlebar.superview else { return "no buttons" }
                return String(format: "close=(%.0f,%.0f) zoom=(%.0f,%.0f) titlebar h=%.0f container y=%.0f h=%.0f frame h=%.0f",
                              close.frame.origin.x, close.frame.origin.y, zoom.frame.origin.x, zoom.frame.origin.y,
                              titlebar.frame.height, container.frame.origin.y, container.frame.height, container.superview?.bounds.height ?? 0)
            }
            NSLog("selftest: buttons %@", frames())
            window?.setContentSize(NSSize(width: 1000, height: 650))
            try? await Task.sleep(nanoseconds: 500_000_000)
            NSLog("selftest: buttons after resize %@", frames())
            statusItem?.simulateHover(true)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            NSLog("selftest: popover after hover-in %d (expected 1)", statusItem?.popoverShown ?? false)
            statusItem?.simulateHover(false)
            try? await Task.sleep(nanoseconds: 700_000_000)
            NSLog("selftest: popover after hover-out %d (expected 0; %@)", statusItem?.popoverShown ?? false, statusItem?.hoverState ?? "")
            let state = AppState.shared
            // The Wi-Fi page looks the network up on appearing. With rules present that lookup could
            // start or stop the core, which a self-test must not do.
            if state.settings.wifiRules.isEmpty, state.settings.wifiDefault == nil {
                MainWindow.show()
                state.page = .networks
                try? await Task.sleep(nanoseconds: 4_500_000_000)
                NSLog("selftest: networks page — ssid found=%d known=%d", state.currentSSID != nil, state.knownNetworks.count)
                state.page = .dashboard
            } else {
                NSLog("selftest: networks page skipped, Wi-Fi rules exist")
            }
            // The main window's glass layers do not come out of `cacheDisplay`, so the banner is
            // drawn in a plain window of its own; what is checked in place is that it is up.
            state.showError("Проверка баннера: сообщение об ошибке занимает место сверху окна и не мешает работать со страницей.")
            try? await Task.sleep(nanoseconds: 500_000_000)
            NSLog("selftest: notice banner — shown=%d", state.notice != nil)
            if let shot = ProcessInfo.processInfo.environment["LXPILOT_SELFTEST_SHOT"], let notice = state.notice {
                let samples = VStack(spacing: 12) {
                    NoticeBanner(notice: notice)
                    NoticeBanner(notice: Notice(text: "Сопряжение с системной службой выполнено.", kind: .info))
                }
                .padding(20)
                .frame(width: 720)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(state)
                let hosting = NSHostingController(rootView: samples)
                let sampleWindow = NSWindow(contentViewController: hosting)
                sampleWindow.isReleasedWhenClosed = false
                sampleWindow.orderFront(nil)
                try? await Task.sleep(nanoseconds: 600_000_000)
                if let view = sampleWindow.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: shot + ".banner.png"))
                }
                sampleWindow.close()
            }
            state.dismissNotice()
            state.report(URLError(.cancelled))
            state.report(CancellationError())
            NSLog("selftest: cancelled errors reported — notice=%d (expected 0)", state.notice != nil)
            AboutWindow.show()
            try? await Task.sleep(nanoseconds: 600_000_000)
            if let about = AboutWindow.window, let view = about.contentView {
                NSLog("selftest: about — visible=%d size=%.0fx%.0f main-capable=%d (expected 1, 360 wide, 0)",
                      about.isVisible, view.frame.width, view.frame.height, about.canBecomeMain)
                if let path = ProcessInfo.processInfo.environment["LXPILOT_SELFTEST_SHOT"],
                   let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
                about.close()
            }
            // A failed start must make the status item blink red until the state changes.
            if state.coreState == .stopped {
                state.coreState = .failed("selftest")
                try? await Task.sleep(nanoseconds: 100_000_000)
                let first = statusItem?.alarmShown ?? false
                try? await Task.sleep(nanoseconds: 600_000_000)
                let second = statusItem?.alarmShown ?? false
                NSLog("selftest: fault blink — blinking=%d phases %d/%d (expected 1, phases differ)", statusItem?.blinking ?? false, first, second)
                state.coreState = .stopped
                try? await Task.sleep(nanoseconds: 200_000_000)
                NSLog("selftest: after clearing fault — blinking=%d alarm=%d (expected 0/0)", statusItem?.blinking ?? false, statusItem?.alarmShown ?? false)
            } else {
                NSLog("selftest: fault blink skipped, core state %@", "\(state.coreState)")
            }
        }
    }

    #if LXPILOT_PRIVATE
    // A snapshot of VPNOnlyEditor alone cannot catch an empty presentation on first click.
    private func checkVPNOnlySheet(in window: NSWindow) async {
        func click(_ target: NSWindow, fromRight: CGFloat, fromTop: CGFloat) {
            let point = NSPoint(x: target.frame.width - fromRight, y: target.frame.height - fromTop)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { exit(1) }
                target.sendEvent(event)
            }
        }
        func fields(in view: NSView) -> [String] {
            if let text = view as? NSTextView { return [text.string] }
            return view.subviews.flatMap { fields(in: $0) }
        }
        guard let policy = AppState.shared.readVPNOnly() else { exit(1) }
        let expected = [policy.domains, policy.addresses].map { $0.joined(separator: "\n") }.sorted()
        for attempt in 1...2 {
            click(window, fromRight: 210, fromTop: 61)
            try? await Task.sleep(for: .milliseconds(700))
            guard let sheet = window.attachedSheet, let content = sheet.contentView else {
                NSLog("selftest-pages: VPN sheet missing")
                exit(1)
            }
            NSLog("selftest-pages: VPN sheet %d %@ fields %d", attempt, NSStringFromSize(sheet.frame.size), fields(in: content).count)
            guard fields(in: content).sorted() == expected else { exit(1) }
            if AppState.shared.vpnOnlySession == nil && (attempt == 1 || !policy.isEmpty) {
                if attempt == 1 {
                    click(sheet, fromRight: 85, fromTop: 35)
                } else {
                    click(sheet, fromRight: 310, fromTop: sheet.frame.height - 34)
                }
                try? await Task.sleep(for: .milliseconds(700))
                guard let form = sheet.attachedSheet, form.frame.width >= 500 else {
                    NSLog("selftest-pages: VPN access sheet missing")
                    exit(1)
                }
                await checkCoveredForm(window: window, sheet: sheet, form: form)
                form.cancelOperation(nil)
                try? await Task.sleep(for: .milliseconds(500))
                guard window.attachedSheet === sheet, sheet.attachedSheet == nil,
                      AppState.shared.windowHasSheet, fields(in: content).sorted() == expected else {
                    NSLog("selftest-pages: VPN editor lost after closing the access form")
                    exit(1)
                }
            }
            sheet.cancelOperation(nil)
            try? await Task.sleep(for: .milliseconds(500))
            guard window.attachedSheet == nil, !AppState.shared.windowHasSheet else {
                NSLog("selftest-pages: VPN dismissal failed")
                exit(1)
            }
        }
    }

    private func checkCoveredForm(window: NSWindow, sheet: NSWindow, form: NSWindow) async {
        func tokenField(in view: NSView) -> NSSecureTextField? {
            if let field = view as? NSSecureTextField { return field }
            for child in view.subviews {
                if let field = tokenField(in: child) { return field }
            }
            return nil
        }
        var stored = LxWrtAccess()
        stored.restore()
        guard stored.error == nil, let content = form.contentView, let field = tokenField(in: content),
              field.stringValue == stored.token else {
            NSLog("selftest-pages: unexpected token field state")
            exit(1)
        }
        let marker = "test-only"
        field.stringValue = marker
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
        window.orderOut(nil)
        try? await Task.sleep(for: .milliseconds(800))
        let covered = !AppState.shared.windowVisible && AppState.shared.windowHasSheet
        window.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: .milliseconds(800))
        let retained = window.attachedSheet === sheet && sheet.attachedSheet === form
        NSLog("selftest-pages: VPN covered %d retained %d", covered, retained)
        guard covered, retained, tokenField(in: content)?.stringValue == marker else { exit(1) }
    }
    #endif
}
#endif
