import Foundation
import Synchronization

// Runs synchronous work, such as a call into the core, off the cooperative pool on at most `limit` threads. A thread
// never runs below utility: every call into the core takes the store's connection lock, which does not pass its
// holder's priority to a waiter, so a background call holding it could keep a call the person waits on waiting.
final class CoreQueue: Sendable {
    static let calls = CoreQueue(limit: max(4, ProcessInfo.processInfo.activeProcessorCount))

    static let blocking = CoreQueue(limit: max(8, ProcessInfo.processInfo.activeProcessorCount))

    private struct Pending {
        let priority: TaskPriority
        let sequence: UInt64
        let start: @Sendable () -> Void
        let abandon: @Sendable () -> Void
    }

    private final class Ticket: Sendable {
        private let state = Mutex((canceled: false, sequence: UInt64?.none))

        var isCanceled: Bool { state.withLock { $0.canceled } }

        func admit(_ enqueue: () -> UInt64) -> Bool {
            state.withLock { state in
                if state.canceled { return false }
                state.sequence = enqueue()
                return true
            }
        }

        func cancel() -> UInt64? {
            state.withLock { state in
                state.canceled = true
                return state.sequence
            }
        }
    }

    private struct State {
        var running = 0
        var sequence: UInt64 = 0
        var pending: [Pending] = []
        var limit: Int
    }

    private let state: Mutex<State>

    init(limit: Int) {
        precondition(limit > 0, "a queue needs room for one job")
        state = Mutex(State(limit: limit))
    }

    var limit: Int { state.withLock { $0.limit } }

    func allow(atLeast limit: Int) {
        let started = state.withLock { state -> [Pending] in
            state.limit = max(state.limit, limit)
            var started: [Pending] = []
            while let next = take(&state) { started.append(next) }
            return started
        }
        for job in started { dispatch(job) }
    }

    var waitingCount: Int { state.withLock { $0.pending.count } }

    func run<T: Sendable>(cancelable: Bool = true, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        let priority = Task.currentPriority
        guard cancelable else { return try await enqueue(Ticket(), priority, work) }
        let ticket = Ticket()
        return try await withTaskCancellationHandler {
            try await enqueue(ticket, priority, work)
        } onCancel: {
            if let sequence = ticket.cancel() { abandon(sequence) }
        }
    }

    func perform(_ work: @escaping @Sendable () -> Void) {
        _ = submit(Task.currentPriority, work, abandon: {})
    }

    private func enqueue<T: Sendable>(
        _ ticket: Ticket, _ priority: TaskPriority, _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let job = Job(work)
        return try await withCheckedThrowingContinuation { continuation in
            let queued = ticket.admit {
                submit(priority) {
                    if ticket.isCanceled {
                        job.discard()
                        continuation.resume(throwing: Self.canceled)
                    } else {
                        continuation.resume(with: job.run())
                    }
                } abandon: {
                    job.discard()
                    continuation.resume(throwing: Self.canceled)
                }
            }
            if !queued {
                job.discard()
                continuation.resume(throwing: Self.canceled)
            }
        }
    }

    static let canceled = MarfaError.canceled(message: "the call was canceled")

    private func abandon(_ sequence: UInt64) {
        let removed = state.withLock { state -> Pending? in
            guard let index = state.pending.firstIndex(where: { $0.sequence == sequence }) else { return nil }
            return state.pending.remove(at: index)
        }
        removed?.abandon()
    }

    private func submit(
        _ priority: TaskPriority, _ start: @escaping @Sendable () -> Void, abandon: @escaping @Sendable () -> Void
    ) -> UInt64 {
        let (sequence, next) = state.withLock { state -> (UInt64, Pending?) in
            state.sequence += 1
            let sequence = state.sequence
            state.pending.append(Pending(priority: priority, sequence: sequence, start: start, abandon: abandon))
            return (sequence, take(&state))
        }
        if let next { dispatch(next) }
        return sequence
    }

    private func take(_ state: inout State) -> Pending? {
        guard state.running < state.limit else { return nil }
        guard
            let best = state.pending.indices.min(by: {
                let (a, b) = (state.pending[$0], state.pending[$1])
                return a.priority != b.priority ? a.priority > b.priority : a.sequence < b.sequence
            })
        else { return nil }
        state.running += 1
        return state.pending.remove(at: best)
    }

    private func dispatch(_ job: Pending) {
        // `enforceQoS`: a block submitted from a thread of a higher class, such as a finished job's, otherwise runs at
        // that class instead of its own.
        let item = DispatchWorkItem(
            qos: DispatchQoS(qosClass: Self.qos(job.priority), relativePriority: 0), flags: .enforceQoS
        ) {
            [self] in
            job.start()
            let next = state.withLock { state -> Pending? in
                state.running -= 1
                return take(&state)
            }
            if let next { dispatch(next) }
        }
        DispatchQueue.global(qos: Self.qos(job.priority)).async(execute: item)
    }

    static func qos(_ priority: TaskPriority) -> DispatchQoS.QoSClass {
        if priority.rawValue >= 0x21 { return .userInteractive }
        if priority >= .high { return .userInitiated }
        if priority >= .medium { return .default }
        return .utility
    }
}

// Releases the work before the caller resumes, so nothing it captured still holds the core, and with it the store.
private final class Job<T: Sendable>: Sendable {
    private let work: Mutex<(@Sendable () throws -> T)?>

    init(_ work: @escaping @Sendable () throws -> T) {
        self.work = Mutex(work)
    }

    func discard() { work.withLock { $0 = nil } }

    func run() -> Result<T, any Error> {
        guard let work = self.work.withLock({ $0.take() }) else {
            preconditionFailure("a job runs once")
        }
        return Result { try translated(work) }
    }
}
