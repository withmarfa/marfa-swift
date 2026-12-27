import Foundation
package import MarfaCore
import Synchronization

// The one place a working copy reaches the core, so the copy can let it go and, for a new sign-in or key, replace
// it. A call holds a lease on the core while it runs; closing or replacing waits for the leases, then drops the
// core, which releases its store. Closing reports done only once the drop is over, whichever caller dropped it.
final class CoreHolder: Sendable {
    private enum Phase {
        case open
        case replacing
        case dropping
        case released
    }

    private struct State {
        var core: (any CoreProtocol)?
        var phase = Phase.open
        var closing = false
        var leases = 0
        var drained: CheckedContinuation<Void, Never>?
        var closers: [CheckedContinuation<Void, Never>] = []
        var handle: Handle
        var epoch = 0
        var keyChanges = 0
        var settling: [UUID: CheckedContinuation<Void, Never>] = [:]

        var isClosing: Bool { closing || phase == .dropping || phase == .released }
        var isSettled: Bool { isClosing || (keyChanges == 0 && phase != .replacing) }

        mutating func takeSettled() -> [CheckedContinuation<Void, Never>] {
            guard isSettled else { return [] }
            defer { settling = [:] }
            return Array(settling.values)
        }
    }

    private let state: Mutex<State>
    private let reopen: (@Sendable (Opening) throws -> any CoreProtocol)?
    /// The server address the copy was opened on, which a new server must share; `nil` where it is not checked.
    private let address: String?
    // A core with no Rust behind it takes no `Stop`, and so makes no call into the glue.
    private let stops: Bool
    private let blocking: CoreQueue

    struct Opening: Sendable {
        let key: String
        let renewer: TokenRenewer?
    }

    // `reopen` makes the core again from a new opening; `nil` where the copy has no server and so no key. A new server
    // at another `address` is refused before anything changes.
    init(
        _ core: any CoreProtocol, reopen: (@Sendable (Opening) throws -> any CoreProtocol)? = nil,
        address: String? = nil, stops: Bool = true, blocking: CoreQueue = .blocking
    ) {
        state = Mutex(State(core: core, handle: Handle(core.heldHandle())))
        self.reopen = reopen
        self.address = address
        self.stops = stops
        self.blocking = blocking
    }

    var handle: Handle { state.withLock { $0.handle } }

    var isClosed: Bool { state.withLock { $0.phase == .released } }

    func beginKeyChange(to url: URL) throws {
        try state.withLock { state in
            if state.isClosing { throw MarfaError.closed(message: Self.closedMessage) }
            if reopen == nil { throw Self.noKey }
            if let address, Self.canonical(address) != KeychainKeyStore.account(for: url) {
                let expected = Self.canonical(address)
                let got = KeychainKeyStore.account(for: url)
                throw MarfaError.wrongServer(
                    expected: expected, got: got,
                    message: "this working copy is for \(expected), not \(got), so it cannot use that server")
            }
            state.keyChanges += 1
            state.epoch += 1
        }
    }

    var isSettled: Bool { state.withLock { $0.isSettled } }

    func endKeyChange() {
        let settled = state.withLock { state in
            state.keyChanges -= 1
            state.epoch += 1
            return state.takeSettled()
        }
        for waiter in settled { waiter.resume() }
    }

    func steadyEpoch() throws -> Int {
        try state.withLock { state in
            if state.isClosing { throw MarfaError.closed(message: Self.closedMessage) }
            if !state.isSettled { throw MarfaError.keyChanging(message: Self.replacingMessage) }
            return state.epoch
        }
    }

    func isSteady(since epoch: Int) throws -> Bool {
        try state.withLock { state in
            if state.isClosing { throw MarfaError.closed(message: Self.closedMessage) }
            return state.keyChanges == 0 && state.phase == .open && state.epoch == epoch
        }
    }

    func steadyEpochAfterKeyChange() async throws -> Int {
        let waiter = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ready = state.withLock { state -> Bool in
                    guard !state.isSettled, !Task.isCancelled else { return true }
                    state.settling[waiter] = continuation
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.settling.removeValue(forKey: waiter) }?.resume()
        }
        return try state.withLock { state in
            if state.isClosing { throw MarfaError.closed(message: Self.closedMessage) }
            if Task.isCancelled { throw CoreQueue.canceled }
            return state.epoch
        }
    }

    func run<T: Sendable>(_ work: @escaping @Sendable (any CoreProtocol) throws -> T) async throws -> T {
        try await queued(on: .calls) { [self] in try with(work) }
    }

    func runBlocking<T: Sendable>(_ work: @escaping @Sendable (any CoreProtocol) throws -> T) async throws -> T {
        try await queued(on: blocking) { [self] in try with(work) }
    }

    // A canceled call on a copy that is closing or closed reports `closed`, which stays true, rather than `canceled`.
    private func queued<T: Sendable>(on queue: CoreQueue, _ work: @escaping @Sendable () throws -> T) async throws -> T
    {
        do {
            return try await queue.run(work)
        } catch MarfaError.canceled(let message) {
            let closed = state.withLock { $0.closing || $0.phase == .dropping || $0.phase == .released }
            throw closed ? MarfaError.closed(message: Self.closedMessage) : MarfaError.canceled(message: message)
        }
    }

    func runUntilCanceled<T: Sendable>(
        _ work: @escaping @Sendable (any CoreProtocol, MarfaCore.Stop?) throws -> T
    ) async throws -> T {
        let stop = stops ? MarfaCore.Stop() : nil
        return try await withTaskCancellationHandler {
            try await queued(on: blocking) { [self] in try with { core in try work(core, stop) } }
        } onCancel: {
            stop?.raise()
        }
    }

    func with<T>(_ work: (any CoreProtocol) throws -> T) throws -> T {
        var core: (any CoreProtocol)? = try lease()
        let result = Result { try translated { try work(core.unsafelyUnwrapped) } }
        // The lease ends only once this reference is gone, so the store is free the moment the last lease is.
        core = nil
        returnLease()
        return try result.get()
    }

    func refuseNewCalls() {
        let settled = state.withLock { state in
            state.closing = true
            return state.takeSettled()
        }
        for waiter in settled { waiter.resume() }
    }

    func close() async {
        let (elected, settled) = state.withLock { state in
            state.closing = true
            return (elect(&state), state.takeSettled())
        }
        for waiter in settled { waiter.resume() }
        if elected {
            await releaseOffThread()
            return
        }
        await withCheckedContinuation { continuation in
            let done = state.withLock { state -> Bool in
                guard state.phase != .released else { return true }
                state.closers.append(continuation)
                return false
            }
            if done { continuation.resume() }
        }
    }

    private static func canonical(_ address: String) -> String {
        URL(string: address).map(KeychainKeyStore.account(for:)) ?? address
    }

    func replace(_ opening: Opening) async throws {
        try state.withLock { state in
            switch state.phase {
            case .dropping, .released: throw MarfaError.closed(message: Self.closedMessage)
            case .replacing: throw MarfaError.keyChanging(message: Self.replacingMessage)
            case .open:
                if state.closing { throw MarfaError.closed(message: Self.closedMessage) }
                if reopen == nil { throw Self.noKey }
                state.phase = .replacing
            }
        }
        guard let reopen else { return }
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Bool in
                guard state.leases > 0 else { return true }
                state.drained = continuation
                return false
            }
            if ready { continuation.resume() }
        }
        _ = try? await background { [self] in dropCore() }
        // The new core goes straight to the holder: a reference held here would outlast a close that waits for this.
        var refusal: (any Error)?
        do {
            try await background { [self] in
                let core = try reopen(opening)
                state.withLock { $0.core = core }
            }
        } catch {
            refusal = error
        }
        let (elected, closedMeanwhile, settled) = state.withLock {
            state -> (Bool, Bool, [CheckedContinuation<Void, Never>]) in
            if let core = state.core, !state.closing {
                state.handle = Handle(core.heldHandle())
                state.phase = .open
                return (false, false, state.takeSettled())
            }
            state.phase = .dropping
            return (true, state.closing, state.takeSettled())
        }
        for waiter in settled { waiter.resume() }
        if elected { await releaseOffThread() }
        if closedMeanwhile { throw MarfaError.closed(message: Self.closedMessage) }
        if let refusal { throw refusal }
    }

    static let closedMessage = "this working copy is closed"
    private static let noKey = MarfaError.noServer(
        message: "this working copy has no server, so it has no key to change")
    private static let replacingMessage = "this working copy is changing its key; ask again"

    private func lease() throws -> any CoreProtocol {
        try state.withLock { state in
            switch state.phase {
            case .dropping, .released: throw MarfaError.closed(message: Self.closedMessage)
            case .replacing:
                throw state.closing
                    ? MarfaError.closed(message: Self.closedMessage)
                    : MarfaError.keyChanging(message: Self.replacingMessage)
            case .open:
                guard !state.closing, let core = state.core else {
                    throw MarfaError.closed(message: Self.closedMessage)
                }
                if state.keyChanges > 0 { throw MarfaError.keyChanging(message: Self.replacingMessage) }
                state.leases += 1
                return core
            }
        }
    }

    private func returnLease() {
        let (elected, drained) = state.withLock { state -> (Bool, CheckedContinuation<Void, Never>?) in
            state.leases -= 1
            guard state.leases == 0 else { return (false, nil) }
            return (elect(&state), state.drained.take())
        }
        if elected { releaseNow() }
        drained?.resume()
    }

    private func elect(_ state: inout State) -> Bool {
        guard state.closing, state.phase == .open, state.leases == 0 else { return false }
        state.phase = .dropping
        return true
    }

    // Releasing a store can block, so the cooperative pool is left free.
    private func releaseOffThread() async {
        _ = try? await background { [self] in releaseNow() }
    }

    private func dropCore() {
        _ = state.withLock { $0.core.take() }
    }

    private func releaseNow() {
        dropCore()
        let closers = state.withLock { state in
            state.phase = .released
            return state.closers.drain()
        }
        for closer in closers { closer.resume() }
    }
}

extension Array {
    mutating func drain() -> [Element] {
        defer { self = [] }
        return self
    }
}
