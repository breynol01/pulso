import Foundation

/// Serializes sync passes and coalesces background requests.
///
/// A HealthKit wake calls the update handler of every observer query at once
/// (one per enabled type). Queueing a full pass per call made one wake cost
/// N passes over N types, and the last observers' completion handlers waited
/// behind all of them. HealthKit stops background delivery for an app that
/// misses its completion handlers three times, so wakes dried up until the
/// app was opened again.
///
/// Rule: at most one coalescing pass is pending at a time. A coalescing
/// request made while that pass hasn't started joins it; once it starts, the
/// next request gets a fresh pass, so data that arrives mid-read isn't missed.
/// Non-coalescing requests (user-visible) always get their own pass.
actor SyncQueue {
    private var chain: Task<Void, Never>?
    private var pending: (id: UUID, task: Task<Void, Never>)?

    func submit(coalesce: Bool, _ work: @escaping @Sendable () async -> Void) async {
        if coalesce, let pending {
            await pending.task.value
            return
        }
        let previous = chain
        let id = UUID()
        let task = Task {
            await previous?.value
            self.started(id)
            await work()
        }
        chain = task
        if coalesce {
            pending = (id, task)
        }
        await task.value
    }

    private func started(_ id: UUID) {
        if pending?.id == id {
            pending = nil
        }
    }
}
