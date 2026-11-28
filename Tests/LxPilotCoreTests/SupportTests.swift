import Foundation
import Testing
@testable import LxPilotCore

@Suite struct SupportTests {
    @Test func russianPlurals() {
        let forms = { (n: Int) in plural(n, "правило", "правила", "правил") }
        #expect(forms(1) == "правило")
        #expect(forms(3) == "правила")
        #expect(forms(5) == "правил")
        #expect(forms(11) == "правил")
        #expect(forms(21) == "правило")
        #expect(forms(112) == "правил")
    }

    @Test func bytes() {
        #expect(formatBytes(0) == "0 B")
        #expect(formatBytes(1023) == "1023 B")
        #expect(formatBytes(1536) == "1.5 KB")
        #expect(formatBytes(-5) == "0 B")
        #expect(formatBytes(5 * 1024 * 1024 * 1024) == "5.0 GB")
    }

    @Test func speedKeepsTenthsOnlyBelowTen() {
        #expect(formatSpeed(532) == "532 B/s")
        #expect(formatSpeed(7475) == "7.3 KB/s")
        #expect(formatSpeed(760_000) == "742 KB/s")
        #expect(formatSpeed(-1) == "0 B/s")
    }

    @Test func menuBarSpeedNeverShowsBytes() {
        #expect(compactSpeed(0) == "0 KB/s")
        #expect(compactSpeed(300) == "0.3 KB/s")
        #expect(compactSpeed(7475) == "7.3 KB/s")
        #expect(compactSpeed(760_000) == "742 KB/s")
        #expect(compactSpeed(10_300_000) == "9.8 MB/s")
    }

    @Test func duration() {
        #expect(formatDuration(3725) == "01:02:05")
        #expect(formatDuration(-3) == "00:00:00")
    }

    @Test func ansiColoursAreRemoved() {
        #expect(stripANSI("\u{1B}[31mFATAL\u{1B}[0m[0000] decode config") == "FATAL[0000] decode config")
    }

    @Test func builtInModesAreTranslatedScenariosAreNot() {
        #expect(modeTitle("Rule") == "По правилам")
        #expect(modeTitle("direct") == "Напрямую")
        #expect(modeTitle("Работа") == "Работа")
    }
}

@Suite struct KeyedSortTests {
    struct Row { let id: String; let name: String; let value: Double }

    /// The fast sort must give exactly what the standard one gives.
    @Test func matchesSortedUsingComparators() {
        var generator = SystemRandomNumberGenerator()
        let names = ["a9.example.org", "a10.example.org", "A.example.org", "б.рф", "10.0.0.2", "10.0.0.10", "", "cdn"]
        let rows = (0..<400).map { _ in
            Row(id: UUID().uuidString, name: names.randomElement(using: &generator)!, value: Double(Int.random(in: 0...4, using: &generator)))
        }
        let tieBreak = KeyPathComparator(\Row.id, comparator: String.StandardComparator.lexical)
        for forward in [true, false] {
            let order: SortOrder = forward ? .forward : .reverse
            let byName = KeyedSort.order(levels: [KeyedSort.texts(rows.map(\.name), forward: forward), KeyedSort.numbers(rows.map(\.value), forward: true)],
                                         ids: rows.map(\.id)).map { rows[$0].id }
            let nameReference = rows.sorted(using: [KeyPathComparator(\Row.name, order: order), KeyPathComparator(\Row.value), tieBreak]).map(\.id)
            #expect(byName == nameReference)

            let byValue = KeyedSort.order(levels: [KeyedSort.numbers(rows.map(\.value), forward: forward)], ids: rows.map(\.id)).map { rows[$0].id }
            let valueReference = rows.sorted(using: [KeyPathComparator(\Row.value, order: order), tieBreak]).map(\.id)
            #expect(byValue == valueReference)
        }
    }

    @Test func digitsCompareAsNumbers() {
        let names = ["a10", "a9", "a100"]
        let order = KeyedSort.order(levels: [KeyedSort.texts(names, forward: true)], ids: ["1", "2", "3"])
        #expect(order.map { names[$0] } == ["a9", "a10", "a100"])
    }

    @Test func equalRowsDoNotDependOnInputOrder() {
        let ids = ["c", "a", "b"]
        let order = KeyedSort.order(levels: [KeyedSort.numbers([1, 1, 1], forward: true)], ids: ids)
        #expect(order.map { ids[$0] } == ["a", "b", "c"])
    }
}
