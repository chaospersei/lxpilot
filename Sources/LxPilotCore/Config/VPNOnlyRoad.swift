#if LXPILOT_PRIVATE
import Foundation

/// The ordinary profile follows the active protection session. The controller alone owns PF,
/// the DNS listener and the narrow tunnel. A Wi-Fi name cannot override a home verdict.
package struct VPNOnlyRoad: Equatable, Sendable {
    package struct Session: Equatable, Sendable {
        package enum Phase: String, Sendable { case active, home, switching, blocked, degraded, unknown }
        package let id: String
        package let phase: Phase
        package let automatic: Bool

        package init(id: String, phase: Phase, automatic: Bool) {
            self.id = id
            self.phase = phase
            self.automatic = automatic
        }

        package var road: Bool { phase == .active }
    }

    package enum Command: Equatable { case start, stop, syncRouting, none }

    /// The rule is an event on entry, never permission to use the start button.
    package struct Entry: Equatable, Sendable {
        package enum Network: Equatable, Sendable {
            case pending, offline, hidden(router: String?), named(String)
        }
        package let network: Network
        package let mode: WiFiMode
        package let action: WiFiAction?

        package init(tracker: WiFiTracker, settings: AppSettings, automatic: Bool) {
            mode = settings.wifiMode
            if tracker.unknown {
                network = .hidden(router: tracker.router)
                action = automatic ? settings.wifiDefault : nil
            } else if tracker.pending {
                network = .pending
                action = nil
            } else if let name = tracker.currentSSID {
                network = .named(name)
                action = WiFiRules.rule(for: name, rules: settings.wifiRules,
                                        fallback: settings.wifiDefault, autoHome: automatic)?.action
            } else {
                network = .offline
                action = nil
            }
        }

        var requestedPower: Bool? {
            action.map { mode == .routing || $0 == .connect }
        }
    }

    private var sessionID: String?
    private var previous: Entry?
    private var manual: Bool?
    private var wanted = false
    private var suspended = false
    private var needsSync = false
    private var waitingForFirstRoad = true
    private var firstActive: TimeInterval?
    private var attempts = 0
    private var retryAt: TimeInterval = 0

    package init() {}

    package mutating func recordManual(_ on: Bool, session: Session, entry: Entry) {
        guard session.road else { return }
        sessionID = session.id
        previous = entry
        wanted = on
        manual = on
        suspended = false
        attempts = 0
        waitingForFirstRoad = false
    }

    package mutating func update(_ session: Session?, entry: Entry, running: Bool,
                                 owner: String?, now: TimeInterval) -> Command {
        guard let session else {
            if running && owner != nil { return .stop }
            guard sessionID != nil else { return .none }
            // The controller stopped. A lookup performed under protection has already
            // consumed the Wi-Fi entry, so the ordinary handler won't see it again.
            let resume = previous == entry ? manual ?? entry.requestedPower ?? wanted : entry.requestedPower
            self = Self()
            return !running && resume == true ? .start : .none
        }
        if sessionID != session.id {
            self = Self()
            sessionID = session.id
        }
        let owned = running && owner != nil
        if session.phase == .home {
            self = Self()
            sessionID = session.id
            waitingForFirstRoad = false
            return owned ? .stop : .none
        }
        if !session.road || (owned && owner != session.id) {
            // Hold the intent across a guard restart, including a manual stop.
            if owned { suspended = true }
            firstActive = nil
            attempts = 0
            return owned ? .stop : .none
        }

        if firstActive == nil { firstActive = now }
        if entry.network == .pending {
            needsSync = true
            return .none
        }
        if previous != entry {
            let carryManual = previous?.network == .pending ? manual : nil
            previous = entry
            manual = carryManual
            wanted = manual ?? entry.requestedPower ?? (running || suspended)
            attempts = 0
            needsSync = true
        }
        suspended = false
        if !wanted { return owned ? .stop : .none }
        if running {
            attempts = 0
            defer { needsSync = false }
            return needsSync && entry.mode == .routing ? .syncRouting : .none
        }
        // An auto-home controller starts a temporary road tunnel before checking
        // the router. A confirmed departure doesn't need this initial grace period.
        if session.automatic && waitingForFirstRoad && now - (firstActive ?? now) < 8 { return .none }
        waitingForFirstRoad = false
        guard attempts == 0 || (attempts < 3 && now >= retryAt) else { return .none }
        attempts += 1
        retryAt = now + (attempts == 1 ? 5 : 15)
        needsSync = false
        return .start
    }
}
#endif
