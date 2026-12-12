import SwiftUI
import Security
import LxPilotCore

// The system service: install, pair, remove.
extension AppState {
    // MARK: - System service (root daemon, mTLS)

    /// The service by its pairing, whether or not the core runs through it right now.
    var serviceClient: LxdClient? {
        guard settings.servicePaired, let identity = serviceIdentity(password: settings.servicePassword) else { return nil }
        return LxdClient(address: settings.serviceAddress, fingerprint: settings.serviceFingerprint, identity: identity)
    }

    var usesNativeTun: Bool {
        CoreVersion(settings.useSystemService ? serviceCoreVersion : coreVersion)?.usesNativeTun == true
    }

    func targetCoreVersion(for snapshot: AppSettings) async -> CoreVersion? {
        // Another client can upgrade the shared daemon while the app stays open.
        if snapshot.useSystemService {
            if let info = try? await serviceClient?.info() { serviceCoreVersion = info.version }
            return CoreVersion(serviceCoreVersion)
        }
        if !isRunning { await refreshVersion() }
        return CoreVersion(coreVersion)
    }

    func refreshServiceStatus() async {
        if coreInstalled {
            let (status, text) = await SystemService.status()
            serviceStatus = status
            serviceStatusText = text
        } else {
            serviceStatus = .notInstalled
            serviceStatusText = ""
        }
        // What the service itself says, over the pairing: its core may be newer or older than ours.
        guard let service = serviceClient, let info = try? await service.info() else {
            serviceCoreVersion = ""
            serviceCanUpdate = false
            return
        }
        serviceCoreVersion = info.version
        serviceCanUpdate = ((try? await service.command(SystemService.updateCommand)) ?? nil) != nil
    }

    /// The service's core against the app's own: `--service=status` only says that they differ.
    private var serviceCoreOrder: ComparisonResult? {
        guard let service = CoreVersion(serviceCoreVersion), let own = CoreVersion(coreVersion) else { return nil }
        return service == own ? .orderedSame : (service < own ? .orderedAscending : .orderedDescending)
    }

    /// Reinstalling from an older binary would take the service back to it.
    var serviceCoreIsNewer: Bool { serviceCoreOrder == .orderedDescending }

    /// The service answered over the pairing, so it runs, whatever the status report thinks of its binary.
    var serviceAnswers: Bool { !serviceCoreVersion.isEmpty }

    var serviceStatusTitle: String {
        // After `lxd update` the service's copy is no longer our binary, which the status report
        // calls a mismatch and we used to call "reinstall needed". The versions tell which side is behind.
        guard serviceStatus == .reinstallNeeded, let order = serviceCoreOrder else { return serviceStatus.title }
        switch order {
        case .orderedDescending: return tr("работает, ядро новее, чем в приложении")
        case .orderedAscending: return tr("работает, ядро старее, чем в приложении")
        case .orderedSame: return serviceStatus.title
        }
    }

    /// Has the service replace its own core: `sing-box lxd update`, which the daemon starts by
    /// name as root (macOS since 1.14.8-lx.52). The updater downloads the latest release, checks
    /// it, swaps the binary, restarts the service and rolls back if the service or its core does
    /// not come up. Returns true when our core ran in the service and is not up afterwards: the
    /// caller starts it again.
    func performServiceUpdate() async -> Bool {
        guard let service = serviceClient else {
            showError(tr("Сначала выполните сопряжение со службой."))
            return false
        }
        serviceBusy = true
        defer {
            serviceBusy = false
            serviceUpdateLine = ""
        }
        let ours = coreState == .running && runningSettings?.useSystemService == true
        // The daemon restarts in the middle: without the pause its silence would be taken for a dead core.
        if ours { endMonitoring() }
        let before = (try? await service.info())?.version ?? serviceCoreVersion
        let wasStarted = (try? await service.status())?.state == "started"
        var finished: LxdCommand?
        var failure: Error?
        do {
            finished = try await follow(SystemService.updateCommand, on: service)
        } catch {
            failure = error
        }
        let back = await waitForService(service)
        await refreshServiceStatus()
        if back {
            reportServiceUpdate(finished, failure: failure, before: before)
        } else {
            showError(tr("Служба не отвечает после обновления ядра. Проверьте журнал \(SystemService.logPath)."))
        }
        guard ours, let running = runningSettings else {
            // The service keeps a stopped core stopped across its restart unless it was installed
            // with `--run`; then the restart would leave a VPN up that nobody asked for.
            if back, !wasStarted, (try? await service.status())?.state == "started" { try? await service.stop() }
            return false
        }
        guard back, await waitForCore(running) else { return true }
        let uptime = (try? await service.stats())?.coreUptimeSeconds ?? 0
        startedAt = Date().addingTimeInterval(-uptime)
        await syncWiFiRouting()   // a restarted core takes its clash mode from the cache file
        beginMonitoring()
        return false
    }

    /// Starts a named command and waits for its run to end. Requests fail while the daemon
    /// restarts; its record of the run survives the restart.
    private func follow(_ name: String, on service: LxdClient) async throws -> LxdCommand {
        var view = try await service.startCommand(name)
        let deadline = Date().addingTimeInterval(600)
        var silentSince: Date?
        while view.isRunning {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            if let next = (try? await service.command(name)) ?? nil {
                silentSince = nil
                view = next
                if !view.lastLine.isEmpty, serviceUpdateLine != view.lastLine { serviceUpdateLine = view.lastLine }
            } else {
                let since = silentSince ?? Date()
                silentSince = since
                if Date().timeIntervalSince(since) > 120 { throw AppError(tr("Служба перестала отвечать во время обновления.")) }
            }
            if Date() > deadline { throw AppError(tr("Обновление ядра службы не закончилось за 10 минут.")) }
        }
        return view
    }

    private func waitForService(_ service: LxdClient) async -> Bool {
        for _ in 0..<30 {
            if await service.isAlive() { return true }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return false
    }

    /// The updater leaves only when the core is started again, but its Clash API may take a moment more.
    private func waitForCore(_ running: AppSettings) async -> Bool {
        for _ in 0..<15 {
            if await core.adoptService(settings: running) { return true }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return false
    }

    private func reportServiceUpdate(_ finished: LxdCommand?, failure: Error?, before: String) {
        guard let finished else {
            if let failure { report(failure) }
            return
        }
        let tail = String(finished.log.trimmingCharacters(in: .whitespacesAndNewlines).suffix(600))
        switch (finished.state, finished.exitCode) {
        case ("done", 0):
            let after = serviceCoreVersion
            if after.isEmpty || after == before {
                showInfo(tr("У службы уже последняя версия ядра (\(before))."))
            } else {
                showInfo(tr("Ядро службы обновлено: \(before) → \(after)."))
            }
        case ("done", 2):
            showError(tr("Новое ядро службы не запустилось, служба вернулась на прежнее:\n\(tail)"))
        case ("done", _):
            showError(tr("Ядро службы не обновлено:\n\(tail)"))
        default:
            showError(tr("Обновление ядра службы прервалось:\n\(tail)"))
        }
    }

    /// Installs the LaunchDaemon from our core binary (one password prompt) and pairs with it.
    func installService() async {
        guard !isRunning else { showError(tr("Отключитесь перед установкой службы.")); return }
        guard coreInstalled else { showError(tr("Сначала скачайте ядро в разделе «Инструменты».")); return }
        serviceBusy = true
        defer { serviceBusy = false }
        do {
            let invite = try await SystemService.install()
            try await completePairing(invite)
            showInfo(tr("Системная служба установлена и сопряжена. TUN теперь включается без запроса пароля."))
        } catch {
            report(error)
        }
        await refreshServiceStatus()
    }

    /// A new invite from an already installed service (ours or singbox-launcher's) and a fresh certificate.
    func pairService() async {
        guard !isRunning else { showError(tr("Отключитесь перед сопряжением.")); return }
        serviceBusy = true
        defer { serviceBusy = false }
        do {
            let invite = try await SystemService.pair()
            try await completePairing(invite)
            showInfo(tr("Сопряжение с системной службой выполнено."))
        } catch {
            report(error)
        }
        await refreshServiceStatus()
    }

    func uninstallService() async {
        guard !isRunning else { showError(tr("Отключитесь перед удалением службы.")); return }
        serviceBusy = true
        defer { serviceBusy = false }
        do {
            try await SystemService.uninstall()
            settings.useSystemService = false
            showInfo(tr("Системная служба удалена. Сопряжение сохранено на случай повторной установки."))
        } catch {
            report(error)
        }
        await refreshServiceStatus()
    }

    func setUseSystemService(_ enabled: Bool) async {
        guard settings.useSystemService != enabled else { return }
        if enabled, !settings.servicePaired { showError(tr("Сначала выполните сопряжение со службой.")); return }
        settings.useSystemService = enabled
        if isRunning { await restart() }
    }

    func completePairing(_ invite: ServiceInvite) async throws {
        // A named invite replaces the client of that name, so a fresh pair every time is fine.
        let client = try await ClientIdentity.generate(password: settings.servicePassword)
        cachedIdentity = nil
        var attempt = 0
        while true {
            do {
                _ = try await ServiceEnroll.enroll(invite: invite, name: SystemService.clientName, certificatePEM: client.certificatePEM)
                break
            } catch let error as URLError where attempt < 5 {
                // The daemon may still be coming up right after install.
                attempt += 1
                _ = error
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        settings.serviceAddress = invite.address
        settings.serviceFingerprint = invite.fingerprint
        settings.useSystemService = true
        guard let lxd, await lxd.isAlive() else {
            throw AppError(tr("Сопряжение принято, но служба не отвечает по mTLS. Проверьте журнал \(SystemService.logPath)."))
        }
    }
}
