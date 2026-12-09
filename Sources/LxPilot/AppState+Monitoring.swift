import SwiftUI
import LxPilotCore

// Everything read from a running core on a schedule: traffic, groups, mode, the latency probe.
extension AppState {
    // MARK: - Monitoring

    func beginMonitoring() {
        endMonitoring()
        pollFailures = 0
        traffic = TrafficMeter()
        nextProxyRefresh = .distantPast
        nextProbe = Date().addingTimeInterval(60)
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollOnce()
                try? await Task.sleep(nanoseconds: self.pollInterval)
            }
        }
        logTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    for try await entry in self.clash.logLines(level: self.settings.logLevel) {
                        self.appendLog(level: entry.type, text: entry.payload)
                    }
                } catch {
                    // The stream drops whenever the core reloads; reconnect below.
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    func endMonitoring() {
        pollTask?.cancel()
        logTask?.cancel()
        pollTask = nil
        logTask = nil
        // `startedAt` is not reset here: this also runs at the start of monitoring, right after the
        // core has come up, and the start time has to outlive that (`forgetRunningConfig` clears it).
        probedNode = nil
        proxyProbe = nil
        autoTestedGroups = []
        groups = []
        mode = ""
        modeList = []
        testingGroups = []
        live.reset()
    }

    /// Once a second normally; every five when nothing shows the numbers (window hidden, icon-only menu bar).
    private var pollInterval: UInt64 {
        !windowVisible && !popoverVisible && settings.menuBarStyle == .icon ? 5_000_000_000 : 1_000_000_000
    }

    func setPopoverVisible(_ visible: Bool) {
        guard popoverVisible != visible else { return }
        popoverVisible = visible
        if visible, isRunning { Task { await pollOnce(force: true) } }
    }

    func setWindowVisible(_ visible: Bool) {
        guard windowVisible != visible else { return }
        windowVisible = visible
        guard visible, isRunning else { return }
        if page == .logs { logStore.flush() }
        Task { await pollOnce(force: true) }
    }

    /// The TUN config depends on whether the Mac has IPv6, and that changes with the network
    /// (`IPv6Follower` decides when a difference is worth a reload).
    private func followHostIPv6() {
        guard let applied = tunHostIPv6, let running = runningSettings, running.tunEnabled, running.hotApply else {
            ipv6Follower = IPv6Follower()
            return
        }
        let host = hostHasGlobalIPv6()
        guard ipv6Follower.shouldReload(applied: applied, hostHasIPv6: host, hostHasNetwork: localIPv4() != nil, now: Date()) else { return }
        tunHostIPv6 = host   // one attempt per change, even if the reload fails
        Task { await reload() }
    }

    private func pollOnce(force: Bool = false) async {
        guard isRunning else { return }
        followHostIPv6()
        do {
            try await pollTraffic()
            pollFailures = 0
        } catch {
            if await pollFailed() { return }
        }
        await refreshOnSchedule(force: force)
    }

    /// Totals, speeds and — when somebody looks at them — the connections.
    private func pollTraffic() async throws {
        let showsWindow = windowVisible || popoverVisible
        let up: Int64
        let down: Int64
        let count: Int
        var memory: Int64?
        var list: [ClashConnection]?
        if let lxd, !showsWindow {
            // Nobody looks at the list: two totals from the daemon instead of every connection.
            let stats = try await lxd.stats()
            up = stats.uplinkTotal
            down = stats.downlinkTotal
            count = stats.connections
        } else {
            let snapshot = try await clash.connections()
            up = snapshot.uploadTotal
            down = snapshot.downloadTotal
            let items = snapshot.connections ?? []
            count = items.count
            list = items
            memory = snapshot.memory
        }
        let speed = traffic.speeds(up: up, down: down, at: Date())
        // Publish at display granularity: a change nobody can read must not redraw anything.
        if displayed(speed.up) != displayed(live.upSpeed) { live.upSpeed = speed.up }
        if displayed(speed.down) != displayed(live.downSpeed) { live.downSpeed = speed.down }
        if live.upTotal != up { live.upTotal = up }
        if live.downTotal != down { live.downTotal = down }
        if let memory, live.memory != memory { live.memory = memory }
        if live.connectionCount != count { live.connectionCount = count }
        if let list {
            if live.connections != list { live.connections = list }
            let rates = traffic.connectionRates(list)
            if live.connectionRates != rates { live.connectionRates = rates }
        }
        let needHistory = showsWindow || settings.menuBarStyle == .speedGraph
        if needHistory { live.appendSample(up: speed.up, down: speed.down) }
    }

    /// A poll went unanswered. Returns true when that means the core is gone.
    private func pollFailed() async -> Bool {
        // Another client of the shared service may be updating its core: the service restarts and
        // the core is briefly down. Stopping it now would make the updater roll back.
        if runningSettings?.useSystemService == true,
           ((try? await lxd?.command(SystemService.updateCommand)) ?? nil)?.isRunning == true {
            pollFailures = 0
            return false
        }
        pollFailures += 1
        // The lxd daemon knows at once whether its core is gone, and why.
        if let lxd, let status = try? await lxd.status(), status.state != "started" {
            let reason = status.lastError.isEmpty ? tr("состояние демона: \(status.state)") : stripANSI(status.lastError)
            coreDied(tr("Ядро остановилось внутри демона lxd (\(reason))."))
            return true
        }
        // A root core cannot report its own exit to us, so repeated silence means it is gone.
        if pollFailures >= 6 {
            coreDied(tr("Ядро перестало отвечать."))
            return true
        }
        return false
    }

    /// What is asked for less often than the traffic: groups and mode every 3 s, the latency
    /// probe every minute, CPU and memory every 3 s while the popover shows them.
    private func refreshOnSchedule(force: Bool) async {
        let now = Date()
        if force || now >= nextProxyRefresh {
            nextProxyRefresh = now.addingTimeInterval(3)
            await refreshProxies()
            await refreshMode()
        }
        if now >= nextProbe {
            await probeProxy()
            // A failed probe is rechecked sooner: the red menu bar should clear as soon as traffic flows again.
            nextProbe = Date().addingTimeInterval(proxyProbe?.ok == false ? 15 : 60)
        }
        if popoverVisible, force || now >= nextResourceSample {
            nextResourceSample = now.addingTimeInterval(3)
            await sampleResources()
        }
    }

    /// CPU and resident memory of this app and the core process, summed. `ps` reads any process,
    /// a root core included, which task_info from here could not.
    private func sampleResources() async {
        var pids = [ProcessInfo.processInfo.processIdentifier]
        if let corePid = await core.corePid() { pids.append(corePid) }
        let result = await Shell.run("/bin/ps", ["-o", "%cpu=,rss=", "-p", pids.map(String.init).joined(separator: ",")])
        // ps exits 1 when one pid is gone but still prints the others; use whatever came back.
        guard let sample = ResourceSample.parse(result.stdout) else { return }
        if live.cpuPercent != sample.cpu { live.cpuPercent = sample.cpu }
        if live.residentBytes != sample.residentBytes { live.residentBytes = sample.residentBytes }
    }

    private func displayed(_ speed: Double) -> String {
        formatSpeed(speed) + compactSpeed(speed)
    }

    func refreshProxies() async {
        guard isRunning, let response = try? await clash.proxies() else { return }
        let snapshot = ProxyGroups.snapshot(response)
        let found = snapshot.groups
        // Delays measured by hand stay until the core has a newer one of its own.
        let newDelays = delays.merging(snapshot.delays) { _, latest in latest }
        if found != groups { groups = found }
        if snapshot.types != proxyTypes { proxyTypes = snapshot.types }
        // A different node means a different exit IP and latency.
        if let node = currentNode?.tag, node != probedNode {
            probedNode = node
            Task {
                await probeProxy()
                await refreshIP()
            }
        }
        if newDelays != delays { delays = newDelays }
        // First sight of a group this session: measure its members once, so the page opens with numbers.
        for group in found where !autoTestedGroups.contains(group.name) {
            autoTestedGroups.insert(group.name)
            Task { await test(group: group) }
        }
    }

    func refreshMode() async {
        guard isRunning, let config = try? await clash.config() else { return }
        let newMode = config.mode ?? ""
        let list = config.modeList ?? []
        if newMode != mode { mode = newMode }
        if list != modeList { modeList = list }
    }

    /// Lines are buffered and shown at most twice a second, and only while the Logs page is on screen.
    private func appendLog(level: String, text: String) {
        logStore.append(level: level, text: text)
        guard !logFlushScheduled else { return }
        logFlushScheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self else { return }
            self.logFlushScheduled = false
            if self.page == .logs, self.windowVisible { self.logStore.flush() }
        }
    }

    func clearLogs() { logStore.clear() }

    // MARK: - Proxies

    func select(group: ProxyGroup, proxy: String) async {
        guard group.isSelectable, group.now != proxy else { return }
        do {
            try await clash.select(group: group.name, proxy: proxy)
            if let index = groups.firstIndex(where: { $0.name == group.name }) {
                groups[index].now = proxy
            }
        } catch {
            report(error)
        }
    }

    /// How each `urltest` group of the running config picks its node: the Clash API does not say.
    var groupModes: [String: GroupMode] { ConfigBuilder.groupModes(activeConfig) }

    /// Forgets the DNS answers the core has cached (with TUN, the system resolver's too).
    func flushDNSCache() async {
        guard isRunning else { return }
        do {
            try await clash.flushDNSCache()
            showInfo(tr("Кэш DNS ядра очищен."))
        } catch {
            report(error)
        }
    }

    func test(group: ProxyGroup) async {
        guard isRunning, !testingGroups.contains(group.name) else { return }
        testingGroups.insert(group.name)
        defer { testingGroups.remove(group.name) }
        let url = settings.testURL
        do {
            let result = try await clash.groupDelay(group.name, url: url)
            // On 1.14.4-lx.33 a `urltest` group answered `{}` even though it did test its members (1.14.8-lx.52
            // lists them), so an empty map must not be read as "everyone failed".
            guard !result.isEmpty else { throw AppError("empty group delay") }
            delays = ProxyGroups.delays(delays, after: result, members: group.all, mode: groupModes[group.name])
        } catch {
            // Older cores have no /group endpoint and urltest groups return nothing: test members one by one.
            let api = clash
            let members = group.all
            let results = await withTaskGroup(of: (String, Int).self, returning: [String: Int].self) { tasks in
                for member in members {
                    tasks.addTask {
                        let delay = (try? await api.proxyDelay(member, url: url)) ?? 0
                        return (member, delay)
                    }
                }
                var collected: [String: Int] = [:]
                for await (member, delay) in tasks { collected[member] = delay }
                return collected
            }
            var updated = delays
            for (member, delay) in results { updated[member] = delay }
            delays = updated
        }
        await refreshProxies()
    }

    func closeConnection(_ id: String) async {
        try? await clash.closeConnection(id)
    }

    func closeAllConnections() async {
        try? await clash.closeAllConnections()
    }

    // MARK: - Network detection

    /// One HTTPS request to the test URL through the mixed inbound, timed end to end.
    func probeProxy() async {
        guard isRunning, !probing else { return }
        probing = true
        defer { probing = false }
        let port = (runningSettings ?? settings).mixedPort
        let result = await ProxyChecker.measure(port: port, url: settings.testURL)
        if isRunning { proxyProbe = result }
    }

    func refreshIP() async {
        guard isRunning else { return }
        ipLoading = true
        defer { ipLoading = false }
        // Ask through our own mixed inbound so the answer is the exit IP regardless of TUN / system proxy state.
        let port = (runningSettings ?? settings).mixedPort
        let session = ProxyChecker.session(port: port, timeout: 8)
        defer { session.invalidateAndCancel() }
        guard let url = URL(string: "https://ipwho.is/"),
              let (data, _) = try? await session.data(from: url),
              let info = try? JSONDecoder().decode(IPInfo.self, from: data), info.ip != nil else {
            ipInfo = nil
            return
        }
        ipInfo = info
    }
}
