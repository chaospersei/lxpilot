import CoreWLAN
import CoreLocation
import SystemConfiguration
import Foundation
import Network
import LxPilotCore

/// Tells which Wi-Fi network the Mac is on and when that may have changed.
///
/// Since macOS 14 `CWInterface.ssid()` answers only to apps with Location Services access, and
/// `networksetup` / `ipconfig` redact the name. The slower `system_profiler` fallback can
/// also return a redacted name. Request access only on an explicit click in Networks.
///
/// Lives on the main actor: `onChange` is called there. The sources of hints do not — CoreWLAN
/// calls its delegate on a thread of its own, and the link is compared on a utility queue — so
/// each of them only hops to the main actor and touches nothing else of the monitor.
@MainActor
final class WiFiMonitor: NSObject, CWEventDelegate, CLLocationManagerDelegate {
    private let client = CWWiFiClient.shared()
    private let path = NWPathMonitor()
    private var onChange: (() -> Void)?
    private var watchTimer: DispatchSourceTimer?
    private var location: CLLocationManager?

    func requestNetworkName() {
        guard Bundle.main.object(forInfoDictionaryKey: "NSLocationUsageDescription") != nil else { return }
        let manager = location ?? CLLocationManager()
        location = manager
        manager.delegate = self
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
                Desktop.open(url)
            }
        default: hint()
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        hint()
    }

    /// What the link watcher saw last; read and written on its queue only.
    private final class LinkMemory: @unchecked Sendable {
        var last: String?
    }

    /// `onChange` is a hint, not a fact: it also fires when a tunnel comes up or the link flaps.
    func start(onChange: @escaping () -> Void) {
        self.onChange = onChange
        client.delegate = self
        try? client.startMonitoringEvent(with: .ssidDidChange)
        try? client.startMonitoringEvent(with: .linkDidChange)
        // CoreWLAN events are not guaranteed without Location access; a path change covers the gap.
        // `@Sendable` spelled out for both handlers: a closure written in main-actor code is taken for
        // main-actor code itself, and Swift 6 traps one that the system then calls from another thread.
        path.pathUpdateHandler = { @Sendable [weak self] _ in self?.hint() }
        path.start(queue: .main)
        // Neither source is complete: an association that ends or begins without an event (a roam
        // caught half-way, a wake from sleep) would leave the last lookup's answer standing for
        // good. The link state itself costs nothing to read, so it is compared every few seconds.
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "lxpilot.wifi-watch", qos: .utility))
        timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
        let memory = LinkMemory()
        timer.setEventHandler { @Sendable [weak self] in
            let link = WiFiMonitor.linkKey
            if let last = memory.last, last != link { self?.hint() }
            memory.last = link
        }
        timer.resume()
        watchTimer = timer
    }

    /// From any thread: passes a hint on to the main actor.
    private nonisolated func hint() {
        Task { @MainActor [weak self] in self?.onChange?() }
    }

    nonisolated func ssidDidChangeForWiFiInterface(withName interfaceName: String) {
        hint()
    }

    nonisolated func linkDidChangeForWiFiInterface(withName interfaceName: String) {
        hint()
    }

    nonisolated static var interfaceName: String { CWWiFiClient.shared().interface()?.interfaceName ?? "en0" }

    /// Link state without Location access: the name is withheld, the radio's own numbers are not.
    nonisolated static var isPoweredOn: Bool { CWWiFiClient.shared().interface()?.powerOn() ?? false }

    nonisolated static var isAssociated: Bool {
        guard let interface = CWWiFiClient.shared().interface(), interface.powerOn() else { return false }
        return interface.interfaceMode() != .none || interface.rssiValue() != 0
    }

    /// Changes when the Mac leaves or joins a network; a roam inside one network keeps it.
    /// The router is part of it: two networks may well hand out the same address.
    nonisolated static var linkKey: String { "\(isAssociated)|\(ipv4(of: interfaceName) ?? "-")|\(routerFingerprint ?? "-")" }

    private nonisolated static func ipv4(of interfaceName: String) -> String? {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
        defer { freeifaddrs(pointer) }
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = item.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  String(cString: entry.ifa_name) == interfaceName else { continue }
            if let host = numericHost(address) { return host }
        }
        return nil
    }

    /// The router behind the Wi-Fi interface, as configd names it: `IPv4.Router=…;
    /// IPv4.RouterHardwareAddress=…`. Nil while there is none — no link, no lease yet, the router
    /// not resolved. It tells one network from another at once and without the name, which is
    /// all a hint needs. Read from the dynamic store: the ARP table itself is closed to an app
    /// without the Local Network permission (`arp` run from one prints nothing).
    nonisolated static var routerFingerprint: String? {
        guard let store = SCDynamicStoreCreate(nil, "LxPilot" as CFString, nil, nil),
              let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Service/[^/]+/IPv4" as CFString) as? [String] else { return nil }
        let interface = interfaceName
        for key in keys {
            guard let state = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
                  state["InterfaceName"] as? String == interface else { continue }
            guard let signature = state["NetworkSignature"] as? String, signature.contains("RouterHardwareAddress") else { return nil }
            return signature
        }
        return nil
    }

    /// The network the Wi-Fi interface is on. A lookup that lands in the middle of a
    /// re-association finds no link or no name, so both are asked again before they are believed.
    nonisolated static func lookup() async -> WiFiLookup {
        let attempts = 3
        for attempt in 0..<attempts {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 1_500_000_000) }
            guard isPoweredOn else { return .none }
            if let ssid = CWWiFiClient.shared().interface()?.ssid(), WiFiLookup.visible(ssid) {
                return .network(ssid)
            }
            guard isAssociated else { continue }
            let result = await Shell.run("/usr/sbin/system_profiler", ["SPAirPortDataType", "-json", "-detailLevel", "basic"])
            if result.ok, let data = result.stdout.data(using: .utf8), let name = parseProfiler(data, interface: interfaceName) {
                return .network(name)
            }
        }
        return isAssociated ? .unknown : .none
    }

    nonisolated static func parseProfiler(_ data: Data, interface: String) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sections = root["SPAirPortDataType"] as? [[String: Any]] else { return nil }
        let interfaces = sections.flatMap { $0["spairport_airport_interfaces"] as? [[String: Any]] ?? [] }
        func name(_ entry: [String: Any]) -> String? {
            guard let current = entry["spairport_current_network_information"] as? [String: Any],
                  let name = current["_name"] as? String, WiFiLookup.visible(name) else { return nil }
            return name
        }
        if let own = interfaces.first(where: { $0["_name"] as? String == interface }) { return name(own) }
        return interfaces.lazy.compactMap(name).first
    }

    /// Networks this Mac has joined before, most preferred first: candidates for a rule.
    nonisolated static func knownNetworks() async -> [String] {
        let result = await Shell.run("/usr/sbin/networksetup", ["-listpreferredwirelessnetworks", interfaceName])
        guard result.ok else { return [] }
        return result.stdout.split(separator: "\n").dropFirst()
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}
