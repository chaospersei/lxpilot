import SwiftUI
import Security
import LxPilotCore

// The system service: install, pair, remove.
extension AppState {
    // MARK: - System service (root daemon, mTLS)

    func refreshServiceStatus() async {
        guard coreInstalled else {
            serviceStatus = .notInstalled
            serviceStatusText = ""
            return
        }
        let (status, text) = await SystemService.status()
        serviceStatus = status
        serviceStatusText = text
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

    private func completePairing(_ invite: ServiceInvite) async throws {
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
