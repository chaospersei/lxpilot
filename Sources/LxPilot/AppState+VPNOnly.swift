#if LXPILOT_PRIVATE
import Foundation
import LxPilotCore

extension AppState {
    private var vpnOnlyFile: URL { Paths.appSupport.appendingPathComponent("vpn-only.json") }

    var vpnOnlySession: String? { VPNOnlyService.read("nonce") }
    var vpnOnlyAutomatic: Bool { VPNOnlyService.read("auto-home") == "1" }
    var vpnOnlyStatus: String {
        switch protection?.phase {
        case nil: return tr("Защита выключена")
        case .active:
            if isRunning, roadOwner != nil {
                if mode == ConfigBuilder.wifiDirectMode { return tr("Защита через LxPilot · остальные подключения напрямую") }
                return tr("В дороге. VPN по профилю и защита выбранных целей активны.")
            }
            return tr("TUN и PF активны")
        case .home: return tr("Дома. Защиту обеспечивает LxWrt, локальный TUN выключен.")
        case .switching: return tr("Переключаем защиту…")
        case .blocked: return tr("VPN недоступен. Цели заблокированы.")
        case .degraded: return tr("Защита нарушена. Проверьте PF и DNS.")
        case .unknown: return tr("Состояние защиты не подтверждено")
        }
    }

    func previewVPNOnly(_ router: VPNOnlyHome, token: String, local: VPNOnlyPolicy) async throws -> VPNOnlyImport {
        guard let before = await VPNOnlyHomeCheck.path(router) else { throw VPNOnlyHome.Status.away }
        let snapshot = try await VPNOnlyHomeCheck.fetch(router, token: token)
        guard await VPNOnlyHomeCheck.path(router) == before else { throw VPNOnlyHome.Status.away }
        try Task.checkCancellation()
        return try VPNOnlyImport(snapshot: snapshot, local: local)
    }

    func observeHome(_ router: VPNOnlyHome, token: String, policy: VPNOnlyPolicy,
                     update: (VPNOnlyHome.Status, Bool?) -> Void) async {
        var monitor = VPNOnlyHome.Monitor()
        while !Task.isCancelled {
            let before = await VPNOnlyHomeCheck.path(router)
            let result: VPNOnlyHome.Status
            var dnsAccess: Bool?
            if before != nil {
                do {
                    let snapshot = try await VPNOnlyHomeCheck.fetch(router, token: token)
                    result = snapshot.assess(policy)
                    dnsAccess = snapshot.dnsAccess
                } catch { result = error }
            } else {
                result = .away
            }
            let after = await VPNOnlyHomeCheck.path(router)
            guard !Task.isCancelled else { return }
            update(monitor.record(result, before: before, after: after), before == after ? dnsAccess : nil)
            if result == .unauthorized || result == .unsupportedAPI { return }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    func startVPNOnly(_ original: VPNOnlyPolicy, home: VPNOnlyHomeAccess? = nil) async {
        guard !vpnOnlyBusy, !isBusy, !isRunning, !VPNOnlyService.exists, let profile = storedProfileConfig,
              let policy = readVPNOnly(), !policy.isEmpty else { return }
        guard policy == original else {
            showError(tr("Список изменился. Откройте редактор заново."))
            return
        }
        guard home == nil || policy.addresses.isEmpty else {
            showError(tr("Автопереход доступен только для списка доменов без IP и подсетей."))
            return
        }
        vpnOnlyBusy = true
        defer { vpnOnlyBusy = false }
        do {
            try await VPNOnlyService.start(profile: ConfigBuilder.serialize(profile), policy: policy,
                                           ipv6: hostHasGlobalIPv6(), home: home)
        } catch { report(error) }
    }

    func stopVPNOnly(_ session: String) async {
        guard !vpnOnlyBusy else { return }
        vpnOnlyBusy = true
        defer { vpnOnlyBusy = false }
        if roadOwner == session || isBusy { await stop() }
        do { try await VPNOnlyService.stop(session) }
        catch { report(error) }
    }

    func readVPNOnly() -> VPNOnlyPolicy? {
        do {
            if !FileManager.default.fileExists(atPath: vpnOnlyFile.path) { return try VPNOnlyPolicy() }
            return try VPNOnlyPolicy.load(from: vpnOnlyFile)
        } catch {
            report(error)
            return VPNOnlyService.exists ? try? VPNOnlyPolicy() : nil
        }
    }

    func saveVPNOnly(_ policy: VPNOnlyPolicy, replacing original: VPNOnlyPolicy) -> Bool {
        guard !VPNOnlyService.exists, !vpnOnlyBusy else { return false }
        guard let current = readVPNOnly() else { return false }
        guard current == original else {
            showError(tr("Список изменился. Откройте редактор заново."))
            return false
        }
        do {
            try policy.save(to: vpnOnlyFile)
            showInfo(tr("Список сохранён. Сетевые настройки не изменились."))
            return true
        } catch {
            report(error)
            return false
        }
    }
}
#endif
