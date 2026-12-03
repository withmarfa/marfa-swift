import Foundation
package import MarfaCore
import Synchronization

// Each stream is its own listener in the core's watch. The feed adds the app's own announcements, the end of
// every stream on close, a new place for each stream when the core is replaced, and the refill of a copy whose
// cursor the server's event log let go.
final class Feed: Sendable {
    struct RefillPace: Sendable {
        var first: Duration
        var most: Duration
        var settle: Duration

        static let standard = RefillPace(first: .seconds(1), most: .seconds(300), settle: .seconds(300))
    }

    enum Event: Sendable {
        case fillBegan(byRefill: Bool)
        case fillEnded
        case refillFailed(MarfaError)
        case announced(Change)
    }

    struct Told: Sendable {
        let change: Change
        let suspensions: Int
    }

    struct Sink: Sendable {
        fileprivate let yield: @Sendable (Change, Int) -> Void
        fileprivate let finish: @Sendable () -> Void

        init(_ continuation: AsyncStream<Change>.Continuation) {
            yield = { change, _ in continuation.yield(change) }
            finish = { continuation.finish() }
        }

        init(_ continuation: AsyncStream<Told>.Continuation) {
            yield = { change, suspensions in continuation.yield(Told(change: change, suspensions: suspensions)) }
            finish = { continuation.finish() }
        }
    }

    struct RefillClock: Sendable {
        private let reading: @Sendable () -> Duration
        private let waiting: @Sendable (Duration) async throws -> Void

        init<C: Clock>(_ clock: C) where C.Duration == Duration {
            let origin = clock.now
            reading = { origin.duration(to: clock.now) }
            waiting = { try await clock.sleep(for: $0) }
        }

        var now: Duration { reading() }

        func sleep(for duration: Duration) async throws { try await waiting(duration) }

        static let continuous = RefillClock(ContinuousClock())
    }

    private struct Refill {
        var running = false
        var waiting: Set<UUID> = []
        var reason: MarfaError?
        // The server answered the follow under the reach the copy was built under and said its cursor aged out. Only then
        // does a refill start by itself: a hydration under another reach replaces the copy instead of filling it in place.
        var vouched = false
        var unfinished = false
        var attempts = 0
        var retryAfter: Duration = .zero
        var filledAt: Duration?
        var task: Task<Void, Never>?
    }

    private struct Stream {
        let sink: Sink
        var subscription: MarfaCore.Subscription?
        var registration: Int?
        var unreachable = false
        var addedWhileSuspended = false
        let announced: Bool
    }

    private struct State {
        var streams: [UUID: Stream] = [:]
        var closed = false
        var suspends = 0
        var suspensions = 0
        var registrations = 0
        var open: Set<Int> = []
        var waitingForEnd: [CheckedContinuation<Void, Never>] = []
        var told: [(Sink, Change?, Int)] = []
        var placing = 0
        var placements: [Placement] = []
        var placingNow = false
        var waitingForPlaces: [CheckedContinuation<Void, Never>] = []
        var refill = Refill()
        var filling = false
        var fillWaiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
        var lastFill: Fill?
        var observer: (@Sendable (Event) -> Void)?

        mutating func tell(_ sink: Sink, _ change: Change?) {
            told.append((sink, change, suspensions))
        }
    }

    private struct Placement {
        let token: UUID
        let registration: Int
        let unreachable: Bool
        let tellsSave: Bool
    }

    private struct Fill {
        let types: [String]
        let tier: MarfaCore.SliceTier
        let edgeTypes: [String]
        let report: MarfaCore.HydrateReport
        let suspensions: Int
    }

    private struct KeyChanged: Error {}

    let holder: CoreHolder
    private let watched: Bool
    private let refillPace: RefillPace
    private let clock: RefillClock
    private let state = Mutex(State())

    init(
        holder: CoreHolder, watched: Bool, refillPace: RefillPace = .standard, clock: RefillClock = .continuous
    ) {
        self.clock = clock
        self.holder = holder
        self.watched = watched
        self.refillPace = refillPace
    }

    private func locked<T: Sendable>(_ body: (inout State) throws -> T) rethrows -> T {
        let (result, told) = try state.withLock { state -> (T, [(Sink, Change?, Int)]) in
            let result = try body(&state)
            return (result, state.told.drain())
        }
        // Finishing a stream runs its termination handler, which takes the lock.
        for (sink, change, suspensions) in told {
            if let change { sink.yield(change, suspensions) } else { sink.finish() }
        }
        return result
    }

    var count: Int { locked { $0.streams.count } }

    var suspensionCount: Int { locked { $0.suspensions } }

    var isClosed: Bool { locked { $0.closed } }

    var isRefilling: Bool { locked { $0.refill.running } }

    func add(
        _ continuation: AsyncStream<Change>.Continuation, as token: UUID = UUID(), announced: Bool = true,
        tellsSave: Bool = true
    ) -> UUID? {
        add(Sink(continuation), as: token, announced: announced, tellsSave: tellsSave)
    }

    func add(_ sink: Sink, as token: UUID = UUID(), announced: Bool = true, tellsSave: Bool = true) -> UUID? {
        let (added, joins) = locked { state -> (Bool, Bool) in
            guard !state.closed else { return (false, false) }
            let suspended = state.suspends > 0
            state.streams[token] = Stream(sink: sink, addedWhileSuspended: suspended, announced: announced)
            return (true, !suspended)
        }
        guard added else {
            sink.finish()
            return nil
        }
        if joins { join(token, tellsSave: tellsSave) }
        return token
    }

    func untilPlaced() async {
        await withCheckedContinuation { continuation in
            let done = locked { state -> Bool in
                guard state.placing > 0 else { return true }
                state.waitingForPlaces.append(continuation)
                return false
            }
            if done { continuation.resume() }
        }
    }

    func observe(_ observer: @escaping @Sendable (Event) -> Void) {
        locked { $0.observer = observer }
    }

    func holds(_ token: UUID) -> Bool { locked { $0.streams[token] != nil } }

    func remove(_ token: UUID) {
        let subscription = locked { state in state.streams.removeValue(forKey: token)?.subscription }
        subscription?.stop()
    }

    func announce(_ write: QueuedWrite) {
        announce(Change(origin: .local(write.kind), itemId: write.itemId, edgeId: write.edgeId))
    }

    func announce(_ change: Change) {
        let (sinks, observer, suspensions) = locked { state in
            (state.streams.values.filter(\.announced).map(\.sink), state.observer, state.suspensions)
        }
        observer?(.announced(change))
        for sink in sinks { sink.yield(change, suspensions) }
    }

    func close() async {
        let (streams, waiters) = locked { state -> ([Stream], [CheckedContinuation<Void, any Error>]) in
            state.closed = true
            state.refill.task?.cancel()
            defer {
                state.streams = [:]
                state.fillWaiters = []
            }
            return (Array(state.streams.values), state.fillWaiters.map(\.continuation))
        }
        for waiter in waiters { waiter.resume(throwing: MarfaError.closed(message: CoreHolder.closedMessage)) }
        for stream in streams { stream.sink.finish() }
        for stream in streams { stream.subscription?.stop() }
        await untilLetGo()
    }

    func suspend() async throws {
        let leaving = try locked { state -> [MarfaCore.Subscription] in
            guard !state.closed else { throw MarfaError.closed(message: CoreHolder.closedMessage) }
            state.suspends += 1
            state.suspensions += 1
            state.refill.vouched = false
            var leaving: [MarfaCore.Subscription] = []
            for token in state.streams.keys {
                if let subscription = state.streams[token]?.subscription { leaving.append(subscription) }
                state.streams[token]?.subscription = nil
                state.streams[token]?.registration = nil
            }
            return leaving
        }
        for subscription in leaving { subscription.stop() }
        await untilLetGo()
    }

    func resume(readsOnly: Bool) {
        let ended = locked { state -> Bool in
            state.suspends -= 1
            return state.suspends == 0 && !state.closed
        }
        if ended { rejoin(readsOnly: readsOnly, afterSuspension: true) }
    }

    func rejoin(readsOnly: Bool, afterSuspension: Bool = false) {
        let (joining, late) = locked { state -> ([UUID], [UUID]) in
            guard state.suspends == 0, !state.closed else { return ([], []) }
            let late = state.streams.filter { afterSuspension || $0.value.addedWhileSuspended }.map(\.key)
            for token in late { state.streams[token]?.addedWhileSuspended = false }
            return (Array(state.streams.keys), late)
        }
        for token in joining { join(token, tellsSave: false) }
        guard readsOnly, !late.isEmpty else { return }
        Task {
            await untilPlaced()
            guard let now = try? await holder.run({ try $0.dataVersion() }) else { return }
            let saved = Change(origin: .saved(dataVersion: now), itemId: nil, edgeId: nil)
            locked { state in
                for token in late {
                    if let stream = state.streams[token] { state.tell(stream.sink, saved) }
                }
            }
        }
    }

    // The claim is made before this returns, so closing or replacing the core waits for the place; the place is taken
    // on the blocking queue, one at a time, with no lock held.
    private func join(_ token: UUID, tellsSave: Bool) {
        guard watched else { return }
        let claimed = locked { state -> Bool in
            guard !state.closed, state.suspends == 0, var stream = state.streams[token],
                stream.registration == nil
            else { return false }
            state.registrations += 1
            stream.registration = state.registrations
            state.streams[token] = stream
            state.open.insert(state.registrations)
            state.placing += 1
            state.placements.append(
                Placement(
                    token: token, registration: state.registrations, unreachable: stream.unreachable,
                    tellsSave: tellsSave))
            return true
        }
        if claimed { placeNext() }
    }

    private func placeNext() {
        let next = locked { state -> Placement? in
            guard !state.placingNow, !state.placements.isEmpty else { return nil }
            state.placingNow = true
            return state.placements.removeFirst()
        }
        guard let next else { return }
        CoreQueue.blocking.perform { [self] in
            place(next)
            locked { $0.placingNow = false }
            placeNext()
        }
    }

    private func place(_ claim: Placement) {
        let token = claim.token
        let listener = Listener(feed: self, token: token, registration: claim.registration)
        let readsToo = claim.tellsSave && holder.handle == .reader
        let joined = Result {
            try holder.with { core in
                let subscription = try core.watch(toldUnreachable: claim.unreachable, listener: listener)
                let version: Int64? = readsToo ? (try? core.dataVersion()) : nil
                return (subscription, version)
            }
        }
        switch joined {
        case .success(let (subscription, version)):
            let (unwanted, placed) = locked { state -> (Bool, [CheckedContinuation<Void, Never>]) in
                var unwanted = true
                if !state.closed, state.suspends == 0, state.streams[token]?.registration == claim.registration {
                    unwanted = false
                    state.streams[token]?.subscription = subscription
                    if let version, let stream = state.streams[token] {
                        state.tell(
                            stream.sink, Change(origin: .saved(dataVersion: version), itemId: nil, edgeId: nil))
                    }
                }
                return (unwanted, stopPlacing(&state))
            }
            if unwanted { subscription.stop() }
            for waiter in placed { waiter.resume() }
        case .failure(let error):
            // A key change refuses the call without ending the stream; it is joined again on resume or rejoin.
            let keyChanging = if case MarfaError.keyChanging = error { true } else { false }
            let (waiters, again) = locked { state -> ([CheckedContinuation<Void, Never>], Bool) in
                var again = false
                if state.streams[token]?.registration == claim.registration {
                    if keyChanging, !state.closed {
                        state.streams[token]?.registration = nil
                        if holder.isSettled {
                            again = true
                        } else {
                            state.streams[token]?.addedWhileSuspended = true
                        }
                    } else {
                        end(&state, token, with: error as? MarfaError ?? .store(message: "\(error)"))
                    }
                }
                return (release(&state, claim.registration) + stopPlacing(&state), again)
            }
            for waiter in waiters { waiter.resume() }
            if again { join(token, tellsSave: claim.tellsSave) }
        }
    }

    private func stopPlacing(_ state: inout State) -> [CheckedContinuation<Void, Never>] {
        state.placing -= 1
        return state.placing == 0 ? state.waitingForPlaces.drain() : []
    }

    fileprivate func heard(_ change: MarfaCore.Change, by token: UUID, registration: Int) {
        let refills = locked { state -> Bool in
            guard var stream = state.streams[token], stream.registration == registration else { return false }
            switch change {
            case .serverUnreachable: stream.unreachable = true
            case .serverReachable: stream.unreachable = false
            case .watchFailed(let reason, _):
                if case .CopyExpired(let why, _, _) = reason {
                    state.refill.waiting.insert(token)
                    state.refill.reason = MarfaError(reason)
                    // The core refuses a copy that was stale already with this reason, asking the server nothing.
                    if why != "catchup_too_old" { state.refill.vouched = true }
                    guard !state.refill.running else { return false }
                    state.refill.running = true
                    if let filledAt = state.refill.filledAt, clock.now - filledAt >= refillPace.settle {
                        state.refill.attempts = 0
                    }
                    return true
                }
            default: break
            }
            state.streams[token] = stream
            for told in Self.translated(change) { state.tell(stream.sink, told) }
            return false
        }
        guard refills else { return }
        let task = Task { [weak self] in _ = await self?.refill() }
        locked { state in
            if state.closed { task.cancel() } else if state.refill.running { state.refill.task = task }
        }
    }

    func hydrate(
        types: [String], tier: MarfaCore.SliceTier, edgeTypes: [String], inPlaceOnly: Bool,
        told: (Result<MarfaCore.HydrateReport, any Error>) -> Void
    ) async throws -> MarfaCore.HydrateReport {
        let waited = try await takeFill()
        defer { releaseFill() }
        let underThisKey = { (state: inout State) in
            state.lastFill.flatMap { $0.suspensions == state.suspensions ? $0 : nil }
        }
        let result: Result<MarfaCore.HydrateReport, any Error>
        do {
            if waited, let filled = locked(underThisKey),
                filled.types == types, filled.tier == tier, filled.edgeTypes == edgeTypes,
                (try? await holder.run({ try $0.status() }).hydration) == .complete
            {
                result = .success(filled.report)
            } else {
                result = .success(
                    try await fill(
                        types: types, tier: tier, edgeTypes: edgeTypes, byRefill: false, inPlaceOnly: inPlaceOnly))
            }
        } catch {
            result = .failure(error)
        }
        told(result)
        return try result.get()
    }

    func catchUp<T: Sendable>(
        _ work: () async throws -> T, told: (Result<T, any Error>) -> Void = { _ in }
    ) async throws -> T {
        _ = try await takeFill()
        defer { releaseFill() }
        locked { $0.lastFill = nil }
        let result: Result<T, any Error>
        do {
            result = .success(try await work())
        } catch {
            result = .failure(error)
        }
        told(result)
        return try result.get()
    }

    // The core refuses a hydration or catch-up that meets another with `invalid`, so they run one at a time.
    private func takeFill() async throws -> Bool {
        let id = UUID()
        var waited = false
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let now = locked { state -> Result<Void, any Error>? in
                    if state.closed { return .failure(MarfaError.closed(message: CoreHolder.closedMessage)) }
                    if Task.isCancelled { return .failure(MarfaError.canceled(message: "the call was canceled")) }
                    guard state.filling else {
                        state.filling = true
                        return .success(())
                    }
                    state.fillWaiters.append((id, continuation))
                    return nil
                }
                if let now { continuation.resume(with: now) } else { waited = true }
            }
        } onCancel: {
            let waiter = locked { state -> CheckedContinuation<Void, any Error>? in
                guard let index = state.fillWaiters.firstIndex(where: { $0.id == id }) else { return nil }
                return state.fillWaiters.remove(at: index).continuation
            }
            waiter?.resume(throwing: MarfaError.canceled(message: "the call was canceled"))
        }
        return waited
    }

    private func releaseFill() {
        let next = locked { state -> CheckedContinuation<Void, any Error>? in
            guard !state.fillWaiters.isEmpty else {
                state.filling = false
                return nil
            }
            return state.fillWaiters.removeFirst().continuation
        }
        next?.resume()
    }

    private func fill(
        types: [String], tier: MarfaCore.SliceTier, edgeTypes: [String], byRefill: Bool, inPlaceOnly: Bool,
        admitted: @escaping @Sendable () -> Bool = { true }
    ) async throws -> MarfaCore.HydrateReport {
        let (suspensions, observer) = locked { state in
            state.lastFill = nil
            if !byRefill { state.refill.unfinished = false }
            return (state.suspensions, state.observer)
        }
        observer?(.fillBegan(byRefill: byRefill))
        // The fill ends before its outcome is told, so no progress read after the outcome asks for the rows again.
        var ended = false
        let end = {
            if !ended { observer?(.fillEnded) }
            ended = true
        }
        defer { end() }
        let report: MarfaCore.HydrateReport
        do {
            report = try await holder.runUntilCanceled { core, stop in
                guard admitted() else { throw KeyChanged() }
                return try core.hydrateWith(
                    types: types, tier: tier, edgeTypes: edgeTypes, inPlaceOnly: inPlaceOnly, stop: stop)
            }
        } catch let error as KeyChanged {
            throw error
        } catch  where !admitted() {
            // A key change reopening the store refuses the lease before `admitted` is asked.
            throw KeyChanged()
        } catch {
            end()
            announce(Change(origin: .refreshed(.unfinished), itemId: nil, edgeId: nil))
            throw error
        }
        locked {
            $0.lastFill = Fill(
                types: types, tier: tier, edgeTypes: edgeTypes, report: report, suspensions: suspensions)
        }
        end()
        announce(Change(origin: .refreshed(.hydrated), itemId: nil, edgeId: nil))
        return report
    }

    private func refill() async {
        while true {
            let next = locked { state -> (delay: Duration, owed: Set<UUID>)? in
                state.refill.waiting = state.refill.waiting.filter { state.streams[$0] != nil }
                guard !state.closed, !state.refill.waiting.isEmpty else {
                    state.refill = Refill(attempts: state.refill.attempts, filledAt: state.refill.filledAt)
                    return nil
                }
                let attempts = state.refill.attempts
                state.refill.attempts += 1
                let backoff =
                    attempts == 0 ? .zero : min(refillPace.first * (1 << min(attempts - 1, 30)), refillPace.most)
                let delay = max(backoff, state.refill.retryAfter)
                state.refill.retryAfter = .zero
                let owed = state.refill.waiting
                state.refill.waiting = []
                return (delay, owed)
            }
            guard let next else { return }
            if next.delay > .zero { try? await clock.sleep(for: next.delay) }
            let failure: MarfaError?
            do {
                _ = try await takeFill()
                defer { releaseFill() }
                failure = try await refillOnce()
            } catch let error as MarfaError where error.isTransient {
                let observer = locked { state in
                    state.refill.waiting.formUnion(next.owed)
                    if case .rateLimited(_, _, let seconds?, _) = error {
                        state.refill.retryAfter = min(.seconds(seconds), Lifecycle.longestWait)
                    }
                    return state.observer
                }
                observer?(.refillFailed(error))
                continue
            } catch {
                failure = error as? MarfaError ?? .store(message: "\(error)")
            }
            guard let failure else { continue }
            locked { state in
                for token in next.owed.union(state.refill.waiting) {
                    if let stream = state.streams[token] {
                        state.tell(stream.sink, Self.stopped(failure))
                    }
                }
                state.refill = Refill(filledAt: state.refill.filledAt)
            }
            return
        }
    }

    private func refillOnce() async throws -> MarfaError? {
        let suspensions = locked { $0.suspensions }
        let status = try await holder.run { try $0.status() }
        let reason = locked { $0.refill.reason } ?? .copyExpired(reason: "catchup_too_old", message: "", server: nil)
        switch status.hydration {
        case .complete:
            return nil
        // A fill the app began and did not finish is its own to carry on.
        case .inProgress where !locked({ $0.refill.unfinished }):
            return nil
        case .stale, .inProgress:
            guard let tier = status.sliceTier, locked({ $0.refill.vouched }) else { return reason }
            do {
                _ = try await fill(
                    types: status.sliceTypes, tier: tier, edgeTypes: status.sliceEdgeTypes, byRefill: true,
                    inPlaceOnly: true,
                    admitted: { [self] in
                        locked { $0.suspensions == suspensions && $0.refill.vouched }
                    })
            } catch is KeyChanged {
                return reason
            } catch let error as MarfaError where error.isTransient {
                locked { $0.refill.unfinished = true }
                throw error
            }
            locked { state in
                state.refill.filledAt = clock.now
                state.refill.unfinished = false
            }
            return nil
        default:
            return reason
        }
    }

    // Resume waiters only once nothing on this thread holds the feed: one may drop the working copy and open the
    // store again at once.
    fileprivate func letGo(by token: UUID, registration: Int, error: MarfaError?) {
        let waiters = locked { state -> [CheckedContinuation<Void, Never>] in
            if state.streams[token]?.registration == registration {
                if let error {
                    end(&state, token, with: error)
                } else {
                    state.streams[token]?.registration = nil
                    state.streams[token]?.subscription = nil
                }
            }
            return release(&state, registration)
        }
        for waiter in waiters { waiter.resume() }
    }

    // A recovery or a key change must not take a place for a stream the core ended on a fault.
    private func end(_ state: inout State, _ token: UUID, with error: MarfaError) {
        guard let stream = state.streams.removeValue(forKey: token) else { return }
        state.tell(stream.sink, Self.stopped(error))
        state.tell(stream.sink, nil)
    }

    private func release(_ state: inout State, _ registration: Int) -> [CheckedContinuation<Void, Never>] {
        state.open.remove(registration)
        guard state.open.isEmpty else { return [] }
        return state.waitingForEnd.drain()
    }

    private func untilLetGo() async {
        await withCheckedContinuation { continuation in
            let done = locked { state -> Bool in
                guard !state.open.isEmpty else { return true }
                state.waitingForEnd.append(continuation)
                return false
            }
            if done { continuation.resume() }
        }
    }

    private static func stopped(_ error: MarfaError) -> Change {
        Change(origin: .stopped(error), itemId: nil, edgeId: nil)
    }

    private static func translated(_ change: MarfaCore.Change) -> [Change] {
        switch change {
        case .applied(let event, let itemId, let edgeId, let cursor):
            return [Change(origin: .server(event: event, cursor: cursor), itemId: itemId, edgeId: edgeId)]
        case .catalogChanged:
            return [Change(origin: .refreshed(.catalog), itemId: nil, edgeId: nil)]
        case .serverUnreachable(let reason, _):
            return [Change(origin: .serverUnreachable(MarfaError(reason)), itemId: nil, edgeId: nil)]
        case .serverReachable:
            return [Change(origin: .serverReachable, itemId: nil, edgeId: nil)]
        case .queueDrained(let report, _):
            let report = DrainReport(report)
            return report.changes() + [Change(origin: .queueDrained(report), itemId: nil, edgeId: nil)]
        case .queueNotDrained(let error, _):
            return [Change(origin: .queueNotDrained(MarfaError(error)), itemId: nil, edgeId: nil)]
        case .saved(let dataVersion, _):
            return [Change(origin: .saved(dataVersion: dataVersion), itemId: nil, edgeId: nil)]
        case .watchFailed(let reason, _):
            return [stopped(MarfaError(reason))]
        case .tableFilled(let itemId, _, _):
            return [Change(origin: .refreshed(.tables), itemId: itemId, edgeId: nil)]
        }
    }
}

// Weak on the feed, which holds the writer's claim on the store; the core holds the listener until `ended` returns.
final class Listener: MarfaCore.ChangeListener, Sendable {
    private struct Weak {
        weak var feed: Feed?
    }

    private let held: Mutex<Weak>
    private let token: UUID
    private let registration: Int

    init(feed: Feed, token: UUID, registration: Int) {
        held = Mutex(Weak(feed: feed))
        self.token = token
        self.registration = registration
    }

    private var feed: Feed? { held.withLock { $0.feed } }

    func changed(change: MarfaCore.Change) {
        feed?.heard(change, by: token, registration: registration)
    }

    func ended(error: MarfaCore.MarfaError?) {
        feed?.letGo(by: token, registration: registration, error: error.map(MarfaError.init))
    }
}
