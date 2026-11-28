import Foundation
import Testing
@testable import LxPilotCore

@MainActor
@Suite struct SerialQueueTests {
    /// Lets every task that is ready run, so that a queued job gets its chance to start.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func jobsRunInOrderAndNeverOverlap() async {
        let queue = SerialQueue()
        var log: [String] = []
        async let first: Void = queue.run {
            log.append("a-start")
            try? await Task.sleep(nanoseconds: 30_000_000)   // a suspended job must still hold the queue
            log.append("a-end")
        }
        await settle()
        async let second: Void = queue.run {
            log.append("b-start")
            await Task.yield()
            log.append("b-end")
        }
        await settle()
        async let third: Void = queue.run { log.append("c") }
        _ = await (first, second, third)
        #expect(log == ["a-start", "a-end", "b-start", "b-end", "c"])
    }

    @Test func resultComesBackToTheCaller() async {
        let queue = SerialQueue()
        let value = await queue.run { 42 }
        #expect(value == 42)
    }

    /// Ten requests for a reload while the core is still starting mean one reload, not ten.
    @Test func requestsWaitingInTheQueueAreMerged() async {
        let queue = SerialQueue()
        var runs = 0
        async let busy: Void = queue.run { try? await Task.sleep(nanoseconds: 40_000_000) }
        await settle()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<10 {
                group.addTask { await queue.runCoalesced("reload") { runs += 1 } }
            }
        }
        await busy
        #expect(runs == 1)
    }

    /// A reload that is already running may have read the old state: a request made now gets its own run.
    @Test func requestDuringARunGetsARunOfItsOwn() async {
        let queue = SerialQueue()
        var runs = 0
        var started = false
        async let first: Void = queue.runCoalesced("reload") {
            started = true
            runs += 1
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        while !started { await Task.yield() }
        await queue.runCoalesced("reload") { runs += 1 }
        await first
        #expect(runs == 2)
    }

    @Test func differentKeysAreNotMerged() async {
        let queue = SerialQueue()
        var log: [String] = []
        async let busy: Void = queue.run { try? await Task.sleep(nanoseconds: 20_000_000) }
        await settle()
        async let a: Void = queue.runCoalesced("reload") { log.append("reload") }
        await settle()
        async let b: Void = queue.runCoalesced("other") { log.append("other") }
        _ = await (busy, a, b)
        #expect(log == ["reload", "other"])
    }
}
