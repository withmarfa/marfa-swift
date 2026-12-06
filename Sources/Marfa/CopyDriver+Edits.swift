import Foundation
import Synchronization

extension Edit {
    // A retype, a re-key, an exact write and a replacement of every property each say something an earlier edit's
    // fields cannot be folded into without changing what the server is asked.
    var isCoalescible: Bool {
        !exact && !replaceProperties && type == nil && sourceId == nil
    }

    // Applies `later` after `self` as two writes would: a later value of a field wins, a property set after it was
    // cleared is set, and one cleared after it was set is cleared. A `null` property clears nothing, so it neither
    // reaches the merged edit nor undoes an earlier value.
    func merged(with later: Edit) -> Edit {
        var merged = self
        for name in later.clearProperties { merged.properties.removeValue(forKey: name) }
        for (name, value) in zip(later.properties.keys, later.properties.values) where value != .null {
            merged.properties[name] = value
            merged.clearProperties.remove(name)
        }
        merged.clearProperties.formUnion(later.clearProperties)
        if let tier = later.tier { merged.tier = tier }
        if later.clearOccurredAt {
            merged.occurredAt = nil
            merged.clearOccurredAt = true
        } else if let occurredAt = later.occurredAt {
            merged.occurredAt = occurredAt
            merged.clearOccurredAt = false
        }
        return merged
    }
}

// What a write made through the driver came to, for a caller that wants the queued write.
final class WriteOutcome: Sendable {
    private enum State {
        case waiting([CheckedContinuation<QueuedWrite, any Error>])
        case done(Result<QueuedWrite, any Error>)
    }

    private let state = Mutex(State.waiting([]))

    static func resolved(_ write: QueuedWrite) -> WriteOutcome {
        let outcome = WriteOutcome()
        outcome.resolve(.success(write))
        return outcome
    }

    func resolve(_ result: Result<QueuedWrite, any Error>) {
        let waiting = state.withLock { state -> [CheckedContinuation<QueuedWrite, any Error>] in
            guard case .waiting(let waiting) = state else { return [] }
            state = .done(result)
            return waiting
        }
        for continuation in waiting { continuation.resume(with: result) }
    }

    func value() async throws -> QueuedWrite {
        try await withCheckedThrowingContinuation { continuation in
            let result = state.withLock { state -> Result<QueuedWrite, any Error>? in
                switch state {
                case .done(let result): return result
                case .waiting(var waiting):
                    waiting.append(continuation)
                    state = .waiting(waiting)
                    return nil
                }
            }
            if let result { continuation.resume(with: result) }
        }
    }
}

/// The write an edit made through ``CopyDriver/update(_:_:)`` comes to.
public struct EditReceipt: Sendable {
    let outcome: WriteOutcome

    /// The queued write that carries the edit, once the driver has queued it.
    ///
    /// Edits to one item made in quick succession on one version share one write. Throws the error the copy refused
    /// this edit with, and waits for the driver to queue the edit: one edit window, or longer while the copy is busy.
    /// Throws `closed` when ``CopyDriver/close()`` could not queue the edit.
    public func queued() async throws -> QueuedWrite {
        try await outcome.value()
    }
}

/// An edit the copy refused when the driver queued it, kept whole for the app.
public struct RejectedEdit: Sendable {
    public var itemId: String
    public var edit: Edit
    public var error: MarfaError
}

struct BufferedEdits {
    struct Part {
        var edit: Edit
        var outcome: WriteOutcome
    }

    var parts: [Part]
    var merged: Edit
    var generation: Int
    var timer: Task<Void, Never>?
    var failures = 0

    var baseVersion: Int64 { parts[0].edit.baseVersion }

    init(_ parts: [Part], generation: Int, failures: Int = 0) {
        self.parts = parts
        merged = parts.dropFirst().reduce(parts[0].edit) { $0.merged(with: $1.edit) }
        self.generation = generation
        self.failures = failures
    }

    mutating func add(_ edit: Edit, outcome: WriteOutcome) {
        parts.append(Part(edit: edit, outcome: outcome))
        merged = merged.merged(with: edit)
    }
}

extension CopyDriver {
    /// Why ``CopyDriver/close()`` could not queue every edit still waiting.
    public enum CloseError: Error, Sendable {
        /// The copy is closed, and these edits, each whole, were never queued.
        case editsNotQueued([RejectedEdit])
    }
}

// Runs one operation at a time, in the order they ask, across suspension points.
final class AsyncLock: Sendable {
    private struct State {
        var held = false
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Bool in
                guard state.held else {
                    state.held = true
                    return true
                }
                state.waiting.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    private func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.waiting.isEmpty else {
                state.held = false
                return nil
            }
            return state.waiting.removeFirst()
        }
        next?.resume()
    }
}
