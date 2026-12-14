import Foundation
import Testing
@testable import LxPilotCore

@Suite struct WiFiRulesTests {
    let home = WiFiRule(ssid: "Home", action: .disconnect)

    @Test func ownRuleThenDefaultThenNothing() {
        #expect(WiFiRules.rule(for: "Home", rules: [home], fallback: .connect)?.action == .disconnect)
        #expect(WiFiRules.rule(for: "Cafe", rules: [home], fallback: .connect)?.action == .connect)
        #expect(WiFiRules.rule(for: "Cafe", rules: [home], fallback: .connect)?.ssid == "Cafe")
        #expect(WiFiRules.rule(for: "Cafe", rules: [home], fallback: nil) == nil)
        #expect(WiFiRules.rule(for: nil, rules: [home], fallback: .connect) == nil)   // no Wi-Fi, no rule
    }

    @Test func switchedOffRuleCountsAsAbsent() {
        var off = home
        off.enabled = false
        #expect(WiFiRules.rule(for: "Home", rules: [off], fallback: nil) == nil)
        #expect(WiFiRules.rule(for: "Home", rules: [off], fallback: .connect)?.action == .connect)
        #expect(!WiFiRules.hasOwnRule("Home", rules: [off]))
        #expect(!WiFiRules.anyActive(rules: [off], fallback: nil))
        #expect(WiFiRules.anyActive(rules: [off], fallback: .disconnect))
    }

    @Test func nameMatchIsExact() {
        #expect(WiFiRules.rule(for: "home", rules: [home], fallback: nil) == nil)
        #expect(WiFiRules.rule(for: "Home 5G", rules: [home], fallback: nil) == nil)
    }
}

/// Scenarios are the bugs this logic went through; each failed in the app before it was fixed.
@Suite struct WiFiTrackerTests {
    @Test func redactedWithoutAnInitialHint() {
        var tracker = WiFiTracker(router: Self.routerA)
        #expect(!WiFiLookup.visible("<redacted>"))
        #expect(!WiFiLookup.visible("<private>"))
        #expect(WiFiLookup.visible("Home"))
        #expect(tracker.lookupFinished(.unknown, startedAt: 0, router: Self.routerA) == .retry(afterSeconds: 5))
        #expect(tracker.unknown && tracker.pending)
        #expect(tracker.lookupFinished(.network("Home"), startedAt: 0, router: Self.routerA) == .apply(ssid: "Home", changed: true))
    }

    static let routerA = "IPv4.Router=192.168.1.1;IPv4.RouterHardwareAddress=aa:aa:aa:aa:aa:aa"
    static let routerB = "IPv4.Router=192.168.1.1;IPv4.RouterHardwareAddress=bb:bb:bb:bb:bb:bb"

    /// A tracker settled on a network, as after launch and one lookup.
    static func settled(on ssid: String, router: String) -> WiFiTracker {
        var tracker = WiFiTracker(router: router)
        #expect(tracker.launchLookup(.network(ssid)) == nil)
        return tracker
    }

    @Test func joiningANetworkAppliesItsRuleOnce() {
        var tracker = WiFiTracker()
        #expect(tracker.hint(router: nil) == .networkMayDiffer)
        #expect(tracker.pending)
        let effect = tracker.lookupFinished(.network("Home"), startedAt: tracker.generation, router: Self.routerA)
        #expect(effect == .apply(ssid: "Home", changed: true))
        #expect(!tracker.pending)
        #expect(tracker.currentSSID == "Home")
        // A later lookup with nothing new: the rule is not applied again, a manual stop stands.
        #expect(tracker.lookupFinished(.network("Home"), startedAt: tracker.generation, router: Self.routerA) == .unchanged)
    }

    /// 2026-11-28: every hint of a burst dropped the direct mode and a lookup set it again four
    /// seconds later, so the mode flickered while the Mac joined a network.
    @Test func burstOfHintsInTheSameNetworkTouchesNothing() {
        var tracker = Self.settled(on: "Home", router: Self.routerA)
        let generation = tracker.generation
        for _ in 0..<6 { #expect(tracker.hint(router: Self.routerA) == .sameNetwork) }
        #expect(!tracker.pending)
        #expect(tracker.generation == generation)
        #expect(tracker.wantsDirectRoutes(WiFiRule(ssid: "Home", action: .disconnect)))
        #expect(tracker.lookupFinished(.network("Home"), startedAt: generation, router: Self.routerA) == .unchanged)
    }

    /// The router is unknown at the first hint and appears with the lease: both hints may mean
    /// another network, the ones after the name is known do not.
    @Test func routerAppearsAfterTheFirstHint() {
        var tracker = WiFiTracker()
        #expect(tracker.hint(router: nil) == .networkMayDiffer)
        #expect(tracker.hint(router: Self.routerA) == .networkMayDiffer)
        #expect(tracker.lookupFinished(.network("Home"), startedAt: tracker.generation, router: Self.routerA) == .apply(ssid: "Home", changed: true))
        #expect(tracker.hint(router: Self.routerA) == .sameNetwork)
    }

    /// 2026-11-25: a lookup that fell into a re-association found no name; that was read as
    /// "no Wi-Fi" for good, and the routing was reset on the same network.
    @Test func withheldNameAfterAHintIsRetriedAndNeverReadAsNoWiFi() {
        var tracker = Self.settled(on: "Home", router: Self.routerA)
        #expect(tracker.hint(router: nil) == .networkMayDiffer)
        let generation = tracker.generation
        var delays: [Int] = []
        for _ in 0..<7 {
            guard case .retry(let delay) = tracker.lookupFinished(.unknown, startedAt: generation, router: nil) else {
                Issue.record("a withheld name after a hint must be retried")
                return
            }
            delays.append(delay)
        }
        #expect(delays == [5, 10, 20, 40, 60, 60, 60])
        #expect(tracker.unknown)
        #expect(tracker.currentSSID == "Home")     // the old name is shown until a lookup says otherwise
        #expect(tracker.pending)                    // …but nothing may depend on it
        #expect(!tracker.wantsDirectRoutes(WiFiRule(ssid: "Home", action: .disconnect)))

        // The name comes back and it is the same network: nothing was entered, yet the hint has to be answered.
        #expect(tracker.lookupFinished(.network("Home"), startedAt: generation, router: Self.routerA) == .apply(ssid: "Home", changed: false))
        #expect(!tracker.unknown)
        #expect(!tracker.pending)
    }

    @Test func withheldNameWithoutAHintKeepsTheOldOne() {
        var tracker = Self.settled(on: "Home", router: Self.routerA)
        #expect(tracker.lookupFinished(.unknown, startedAt: tracker.generation, router: Self.routerA) == .keepPrevious)
        #expect(tracker.currentSSID == "Home")
        #expect(!tracker.unknown)
    }

    /// A lookup takes seconds. One started before the latest hint names a network the Mac may
    /// have left already; acting on it would bring the direct mode back in someone else's network.
    @Test func lookupStartedBeforeTheLatestHintIsDropped() {
        var tracker = Self.settled(on: "Home", router: Self.routerA)
        _ = tracker.hint(router: nil)
        let started = tracker.generation
        _ = tracker.hint(router: Self.routerB)
        #expect(tracker.lookupFinished(.network("Home"), startedAt: started, router: Self.routerB) == .stale)
        #expect(tracker.pending)
        #expect(tracker.lookupFinished(.network("Cafe"), startedAt: tracker.generation, router: Self.routerB) == .apply(ssid: "Cafe", changed: true))
    }

    @Test func leavingWiFiForgetsTheNetworkSoComingBackAppliesItsRuleAgain() {
        var tracker = Self.settled(on: "Home", router: Self.routerA)
        _ = tracker.hint(router: nil)
        #expect(tracker.lookupFinished(.none, startedAt: tracker.generation, router: nil) == .apply(ssid: nil, changed: true))
        #expect(tracker.currentSSID == nil)
        _ = tracker.hint(router: Self.routerA)
        #expect(tracker.lookupFinished(.network("Home"), startedAt: tracker.generation, router: Self.routerA) == .apply(ssid: "Home", changed: true))
    }

    /// Two networks may hand out the same gateway address; the hardware address tells them apart.
    @Test func anotherRouterAtTheSameAddressIsAnotherNetwork() {
        var tracker = Self.settled(on: "Home", router: Self.routerA)
        #expect(tracker.hint(router: Self.routerB) == .networkMayDiffer)
        // Same name behind another router (a mesh): the rule is not re-applied as for a new
        // network, but the hint is answered.
        #expect(tracker.lookupFinished(.network("Home"), startedAt: tracker.generation, router: Self.routerB) == .apply(ssid: "Home", changed: false))
    }

    @Test func launchWithTheNameWithheldAsksAgain() {
        var tracker = WiFiTracker(router: Self.routerA)
        #expect(tracker.launchLookup(.unknown) == 5)
        #expect(tracker.unknown)
        #expect(tracker.pending)
        #expect(tracker.lookupFinished(.network("Home"), startedAt: tracker.generation, router: Self.routerA) == .apply(ssid: "Home", changed: true))
    }

    @Test func directRoutesOnlyOnANamedNetworkWhoseRuleSaysSo() {
        let tracker = Self.settled(on: "Home", router: Self.routerA)
        #expect(tracker.wantsDirectRoutes(WiFiRule(ssid: "Home", action: .disconnect)))
        #expect(!tracker.wantsDirectRoutes(WiFiRule(ssid: "Home", action: .connect)))
        #expect(!tracker.wantsDirectRoutes(nil))
    }
}
