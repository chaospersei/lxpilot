#if LXPILOT_PRIVATE
import Foundation
import LxPilotCore

extension AppState {
    var roadOwner: String? { ConfigBuilder.roadOwner(activeConfig) }

    private func entry(_ session: VPNOnlyRoad.Session?) -> VPNOnlyRoad.Entry {
        .init(tracker: wifiTracker, settings: settings, automatic: session?.automatic == true)
    }

    func recordManualPower(_ on: Bool) {
        guard !vpnOnlyBusy, let session = VPNOnlyService.observation, isRunning == on else { return }
        road.recordManual(on, session: session, entry: entry(session))
    }

    var canStartRoadProfile: Bool {
        !vpnOnlyBusy && VPNOnlyService.observation?.road == true
    }

    func watchProtection() {
        roadTask?.cancel()
        roadTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.followProtection()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func protectionCommand() -> VPNOnlyRoad.Command {
        let current = VPNOnlyService.observation
        if protection != current { protection = current }
        guard !isBusy, !vpnOnlyBusy else { return .none }
        return road.update(current, entry: entry(current), running: isRunning,
                           owner: roadOwner, now: ProcessInfo.processInfo.systemUptime)
    }

    func buildRoadProfile(_ profile: JSON, settings: AppSettings, hostIPv6: Bool,
                          version: CoreVersion?) async throws -> JSON {
        guard canStartRoadProfile, let session = VPNOnlyService.observation,
              roadOwner == nil || roadOwner == session.id else {
            throw VPNOnlyError.unsupported("road unavailable")
        }
        let inputs = try VPNOnlyService.roadInputs(session.id)
        let result = try ConfigBuilder.roadProfile(profile, settings: settings, hostIPv6: hostIPv6,
                                                  version: version, policy: inputs.policy,
                                                  session: session.id, port: inputs.port)
        try await VPNOnlyService.checkRoad(session.id)
        return result
    }

    func verifyRoadProfile(_ config: JSON) async throws {
        guard let id = ConfigBuilder.roadOwner(config) else { return }
        try await VPNOnlyService.checkRoad(id)
    }
}
#endif
