import SwiftUI
import LxPilotCore

extension AppState {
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
    func serviceIdentity(password: String) -> SecIdentity? {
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
}
