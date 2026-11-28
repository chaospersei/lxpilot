import Foundation
import Testing
@testable import LxPilotCore

private func connection(_ id: String, bytes: Int64) throws -> ClashConnection {
    let json = #"{"id":"\#(id)","metadata":{"network":"tcp"},"upload":0,"download":\#(bytes)}"#
    return try JSONDecoder().decode(ClashConnection.self, from: Data(json.utf8))
}

@Suite struct TrafficMeterTests {
    let start = Date(timeIntervalSinceReferenceDate: 1000)

    @Test func firstPollHasNothingToCompareWith() {
        var meter = TrafficMeter()
        let speed = meter.speeds(up: 5_000_000, down: 9_000_000, at: start)
        #expect(speed.up == 0)
        #expect(speed.down == 0)
    }

    @Test func speedIsTheDifferenceOverTheInterval() {
        var meter = TrafficMeter()
        _ = meter.speeds(up: 1000, down: 2000, at: start)
        let one = meter.speeds(up: 1500, down: 4000, at: start.addingTimeInterval(1))
        #expect(one.up == 500)
        #expect(one.down == 2000)
        // The idle poll runs every five seconds: the same bytes are a fifth of the speed.
        let five = meter.speeds(up: 2500, down: 4000, at: start.addingTimeInterval(6))
        #expect(five.up == 200)
        #expect(five.down == 0)
    }

    @Test func totalsThatWentDownAreNotNegativeSpeed() {
        var meter = TrafficMeter()
        _ = meter.speeds(up: 9000, down: 9000, at: start)
        let after = meter.speeds(up: 10, down: 20, at: start.addingTimeInterval(1))   // the core restarted
        #expect(after.up == 0)
        #expect(after.down == 0)
    }

    @Test func twoPollsAlmostTogetherDoNotExplode() {
        var meter = TrafficMeter()
        _ = meter.speeds(up: 0, down: 0, at: start)
        let speed = meter.speeds(up: 100, down: 100, at: start.addingTimeInterval(0.001))
        #expect(speed.up == 500)   // over the 0.2 s floor, not over a millisecond
    }

    @Test func ratesPerConnection() throws {
        var meter = TrafficMeter()
        _ = meter.speeds(up: 0, down: 0, at: start)
        let first = meter.connectionRates([try connection("a", bytes: 1000)])
        #expect(first.isEmpty)   // first sight: no rate yet
        _ = meter.speeds(up: 0, down: 0, at: start.addingTimeInterval(2))
        let rates = meter.connectionRates([try connection("a", bytes: 5000), try connection("b", bytes: 700)])
        #expect(rates == ["a": 2000])
        _ = meter.speeds(up: 0, down: 0, at: start.addingTimeInterval(3))
        // A closed connection leaves; one that came back under the same id would start over.
        let later = meter.connectionRates([try connection("b", bytes: 900)])
        #expect(later == ["b": 200])
    }
}

@Suite struct IPv6FollowerTests {
    /// Asks the follower at a given second. A wrapper: the expectation macro cannot call a
    /// mutating member inside a larger expression.
    final class Probe {
        var follower = IPv6Follower()
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        func reload(applied: Bool?, hostIPv6: Bool, network: Bool = true, at second: Double) -> Bool {
            follower.shouldReload(applied: applied, hostHasIPv6: hostIPv6, hostHasNetwork: network, now: start.addingTimeInterval(second))
        }
    }

    @Test func aDifferenceHasToLastTenSeconds() {
        let probe = Probe()
        #expect(!probe.reload(applied: false, hostIPv6: true, at: 0))
        #expect(!probe.reload(applied: false, hostIPv6: true, at: 9))
        #expect(probe.reload(applied: false, hostIPv6: true, at: 10))
        // Asked once: the caller records the new state, and until it does the clock starts over.
        #expect(!probe.reload(applied: false, hostIPv6: true, at: 11))
    }

    @Test func aFlickerStartsTheClockOver() {
        let probe = Probe()
        #expect(!probe.reload(applied: true, hostIPv6: false, at: 0))
        #expect(!probe.reload(applied: true, hostIPv6: true, at: 5))
        #expect(!probe.reload(applied: true, hostIPv6: false, at: 12))
        #expect(probe.reload(applied: true, hostIPv6: false, at: 22))
    }

    /// Between two networks the Mac has no address at all; that is not "a network without IPv6".
    @Test func noNetworkIsNotNoIPv6() {
        let probe = Probe()
        for second in 0..<30 {
            #expect(!probe.reload(applied: true, hostIPv6: false, network: false, at: Double(second)))
        }
    }

    @Test func nothingToFollowWithoutTUN() {
        let probe = Probe()
        #expect(!probe.reload(applied: nil, hostIPv6: true, at: 0))
        #expect(!probe.reload(applied: nil, hostIPv6: true, at: 60))
    }
}

@Suite struct ProxyGroupsTests {
    @Test func groupsFollowTheConfigOrderAndSkipGLOBAL() throws {
        let body = #"{"proxies":{"auto":{"type":"URLTest","now":"node-2","all":["node-1","node-2"],"history":[]},"GLOBAL":{"type":"Fallback","now":"proxy","all":["proxy","auto","node-1","node-2","direct-out"],"history":[]},"proxy":{"type":"Selector","now":"auto","all":["auto","node-1","node-2"],"history":[]},"node-1":{"type":"VLESS","history":[{"time":"2026-11-12T10:00:00Z","delay":300},{"time":"2026-11-12T10:05:00Z","delay":142}]},"node-2":{"type":"Trojan","history":[]},"direct-out":{"type":"Direct","history":[]}}}"#
        let snapshot = ProxyGroups.snapshot(try JSONDecoder().decode(ClashProxiesResponse.self, from: Data(body.utf8)))
        #expect(snapshot.groups.map(\.name) == ["proxy", "auto"])
        #expect(snapshot.groups.first?.now == "auto")
        #expect(snapshot.groups.last?.all == ["node-1", "node-2"])
        #expect(snapshot.types["node-2"] == "Trojan")
        #expect(snapshot.delays == ["node-1": 142])   // the latest measurement
    }
}

@Suite struct ResourceSampleTests {
    @Test func sumsTheAppAndTheCore() throws {
        let sample = try #require(ResourceSample.parse("  1.5  51200\n 12.0 102400\n"))
        #expect(sample.cpu == 13.5)
        #expect(sample.residentBytes == 153_600 * 1024)
    }

    @Test func nothingUsableIsNotZero() {
        #expect(ResourceSample.parse("") == nil)
        #expect(ResourceSample.parse("garbage\n") == nil)
    }
}
