import Foundation

/// Sorting rows by keys taken out once, over plain indices. Sorting the rows themselves through
/// `KeyPathComparator` spends most of its time copying rows and reading key paths — measured at
/// 0.1 s for 3000 connection rows, every second.
package enum KeyedSort {
    /// Compares the rows at two indices by one column.
    package typealias Level = (Int, Int) -> ComparisonResult

    package static func numbers(_ keys: [Double], forward: Bool) -> Level {
        { a, b in
            keys[a] == keys[b] ? .orderedSame : ((keys[a] < keys[b]) == forward ? .orderedAscending : .orderedDescending)
        }
    }

    /// Finder-like order: case-insensitive, digits as numbers ("a9" before "a10").
    package static func texts(_ keys: [String], forward: Bool) -> Level {
        { a, b in
            let result = keys[a].localizedStandardCompare(keys[b])
            if result == .orderedSame || forward { return result }
            return result == .orderedAscending ? .orderedDescending : .orderedAscending
        }
    }

    /// Indices `0..<ids.count` ordered by the levels in turn; rows equal on every level fall back
    /// to their id, so the order never depends on the order of the input.
    package static func order(levels: [Level], ids: [String]) -> [Int] {
        var order = Array(ids.indices)
        order.sort { a, b in
            for level in levels {
                let result = level(a, b)
                if result != .orderedSame { return result == .orderedAscending }
            }
            return ids[a] < ids[b]
        }
        return order
    }
}
