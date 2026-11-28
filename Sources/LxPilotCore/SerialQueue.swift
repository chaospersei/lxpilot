import Foundation

/// Runs async jobs one at a time, in the order they were asked for. A job that suspends does not
/// let the next one in — which is the whole point: the commands to the core (start, stop, reload)
/// are asked for from many places, and two of them interleaved leave the app believing one
/// state while the core is in another.
///
/// A job must not submit to its own queue and wait for the result: it would wait for itself.
@MainActor
package final class SerialQueue {
    private var tail: Task<Void, Never>?
    private var waiting: [String: Task<Void, Never>] = [:]

    package init() {}

    @discardableResult
    package func run<T: Sendable>(_ job: @escaping @MainActor () async -> T) async -> T {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            return await job()
        }
        tail = Task { @MainActor in _ = await task.value }
        return await task.value
    }

    /// For a job that is asked for in bursts and reads the latest state when it runs — a config
    /// reload. Requests that arrive while one is still waiting in the queue join it instead of
    /// queueing another; once it has started, the next request needs a run of its own, because
    /// the running one may already have read the state.
    package func runCoalesced(_ key: String, _ job: @escaping @MainActor () async -> Void) async {
        if let pending = waiting[key] {
            await pending.value
            return
        }
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            self.waiting[key] = nil
            await job()
        }
        waiting[key] = task
        tail = task
        await task.value
    }
}
