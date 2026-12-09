import Foundation

/// Turns the core's running totals into speeds. The core reports bytes since it started; a speed
/// is the difference between two polls over the time between them.
package struct TrafficMeter {
    private var lastUp: Int64 = -1
    private var lastDown: Int64 = -1
    private var lastTime = Date.distantPast
    private var lastBytes: [String: Int64] = [:]
    private var elapsed = 1.0

    package init() {}

    /// Bytes per second since the previous call; zero on the first one, which has nothing to
    /// compare with. A total that went down (the core restarted) counts as no traffic, not negative.
    package mutating func speeds(up: Int64, down: Int64, at now: Date) -> (up: Double, down: Double) {
        // Two polls can land almost together (a forced one right after a scheduled one): a floor
        // keeps a few bytes over a few milliseconds from reading as megabytes per second.
        elapsed = max(now.timeIntervalSince(lastTime), 0.2)
        lastTime = now
        defer {
            lastUp = up
            lastDown = down
        }
        guard lastUp >= 0 else { return (0, 0) }
        return (Double(max(up - lastUp, 0)) / elapsed, Double(max(down - lastDown, 0)) / elapsed)
    }

    /// Bytes per second by connection id, over the interval of the latest `speeds` call. A
    /// connection seen for the first time has no rate yet.
    package mutating func connectionRates(_ connections: [ClashConnection]) -> [String: Double] {
        var seen: [String: Int64] = [:]
        var rates: [String: Double] = [:]
        for connection in connections {
            seen[connection.id] = connection.totalBytes
            if let previous = lastBytes[connection.id] {
                rates[connection.id] = Double(max(connection.totalBytes - previous, 0)) / elapsed
            }
        }
        lastBytes = seen
        return rates
    }
}

/// The TUN config depends on whether the Mac has IPv6 (`ConfigBuilder.overlay`), and that changes
/// with the network. This decides when the difference is worth a reload: it has to last, because
/// the address arrives seconds after the link.
package struct IPv6Follower {
    private var changedAt: Date?
    package static let patience: TimeInterval = 10

    package init() {}

    /// `applied` — what the running TUN config assumed, nil when there is nothing to follow (no
    /// TUN, or a core that cannot take a config on the fly). Returns true once: the caller then
    /// reloads and records the new assumption.
    package mutating func shouldReload(applied: Bool?, hostHasIPv6: Bool, hostHasNetwork: Bool, now: Date) -> Bool {
        // No network at all is not "no IPv6": the next one decides.
        guard let applied, hostHasIPv6 != applied, hostHasIPv6 || hostHasNetwork else {
            changedAt = nil
            return false
        }
        guard let since = changedAt else {
            changedAt = now
            return false
        }
        guard now.timeIntervalSince(since) >= Self.patience else { return false }
        changedAt = nil
        return true
    }
}

package enum ProxyGroups {
    package struct Snapshot {
        package let groups: [ProxyGroup]
        package let types: [String: String]
        /// The latest measured delay of every proxy that has one.
        package let delays: [String: Int]
    }

    /// Groups in the order of the config (the core lists it in `GLOBAL.all`); `GLOBAL` itself is
    /// not a group the user switches.
    package static func snapshot(_ response: ClashProxiesResponse) -> Snapshot {
        var types: [String: String] = [:]
        var delays: [String: Int] = [:]
        for (name, info) in response.proxies {
            types[name] = info.type
            if let last = info.history?.last?.delay { delays[name] = last }
        }
        var position: [String: Int] = [:]
        for (index, name) in (response.proxies["GLOBAL"]?.all ?? []).enumerated() { position[name] = index }
        var groups: [ProxyGroup] = []
        for (name, info) in response.proxies {
            guard let members = info.all, name != "GLOBAL" else { continue }
            groups.append(ProxyGroup(name: name, type: info.type, now: info.now ?? "", all: members))
        }
        groups.sort { a, b in
            let pa = position[a.name] ?? Int.max
            let pb = position[b.name] ?? Int.max
            return pa == pb ? a.name < b.name : pa < pb
        }
        return Snapshot(groups: groups, types: types, delays: delays)
    }

    /// Delays after a test of one group: the core answers with the members that replied. A member
    /// it left out did not answer and reads as timed out, except in a `failover` group: that one
    /// stops at the first live node, so the members below the last one that replied were not
    /// asked at all and lose their delay instead.
    package static func delays(_ known: [String: Int], after result: [String: Int], members: [String], mode: GroupMode?) -> [String: Int] {
        var delays = known
        let probed = mode == .failover ? (members.lastIndex { result[$0] != nil }).map { $0 + 1 } ?? members.count : members.count
        for (index, member) in members.enumerated() {
            delays[member] = index < probed ? (result[member] ?? 0) : nil
        }
        return delays
    }
}

package enum ResourceSample {
    /// Sums `ps -o %cpu=,rss=` lines: CPU in percent, resident memory in bytes (ps reports kilobytes).
    package static func parse(_ output: String) -> (cpu: Double, residentBytes: Int64)? {
        var cpu = 0.0
        var rssKB: Int64 = 0
        var lines = 0
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2, let c = Double(parts[0]), let r = Int64(parts[1]) else { continue }
            cpu += c
            rssKB += r
            lines += 1
        }
        return lines > 0 ? (cpu, rssKB * 1024) : nil
    }
}
