import Foundation
internal import MarfaCore
import Synchronization

/// What a working copy is doing with its server, as ``CopyUpdate/connection`` tells it.
public enum CopyConnection: Sendable, Hashable {
    /// The copy has no server to follow: it was opened without one, or it is a reader, which hears the writer's
    /// saves instead.
    case local
    /// The copy must be hydrated before it can follow. A ``CopyDriver`` hydrates it; without one, the app does.
    ///
    /// The reason is an error with ``MarfaError/isHydrationNeeded``, such as `copyExpired` or `instanceChanged`;
    /// for a copy with no completed hydration, the error the app's last catch-up or hydration failed with; or
    /// `nil` before one has failed. A failure that may mend itself shows the copy `.offline` instead, and when its
    /// wait ends the copy is `.needsHydration` again with the same reason.
    case needsHydration(MarfaError?)
    /// The copy is asking its server.
    case connecting
    /// The copy reached its server and follows its events.
    case following
    /// The server can't be reached for now, for this error. The copy tries again by itself, further apart each
    /// time, and never sooner than a rate limit asks.
    case offline(MarfaError)
    /// The follow, or the app's own ``WorkingCopy/catchUp()`` or
    /// ``WorkingCopy/hydrate(types:tier:edgeTypes:inPlaceOnly:)``, stopped with an error that asking again may not
    /// clear, such as a refusal from the server, a fault in the store, `noCatalog` or `wrongServer`.
    ///
    /// The copy tries again every five minutes, and follows again only once a catch-up or a hydration succeeds. An
    /// error the app's own arguments caused, a canceled call and a failure that may mend itself do not change it.
    /// For a reader, the core ended its watch of the writer's saves on a fault; the reader takes it again by
    /// itself and is `.local` once it has.
    case stopped(MarfaError)
    /// The server refused the copy's key or sign-in. Nothing is tried again until ``WorkingCopy/use(_:)`` gives the
    /// copy a new one.
    case keyRefused(MarfaError)
    /// The copy was closed, which is the last update.
    case closed

    /// Whether the copy follows its server now.
    public var isFollowing: Bool { self == .following }
}

/// How far a hydration has got, as ``CopyUpdate/fill`` tells it while one runs.
public struct FillProgress: Sendable, Hashable {
    public var listed: UInt64
    /// The items the slice held on the server when the hydration started; `nil` where the server didn't count them.
    public var expected: UInt64?

    public init(listed: UInt64, expected: UInt64?) {
        self.listed = listed
        self.expected = expected
    }

    /// `listed` against `expected`, from 0 to 1; `nil` without `expected`.
    public var fraction: Double? {
        guard let expected else { return nil }
        guard expected > 0 else { return 1 }
        return min(Double(listed) / Double(expected), 1)
    }
}

/// What to read again after a ``CopyUpdate``.
public enum Reread: Sendable, Hashable {
    /// Read the whole copy again, the type catalog included.
    case everything
    /// Read these parts again; any part not named is unchanged, except for what ``Parts/catalog`` says of items.
    case parts(Parts)

    public struct Parts: Sendable, Hashable {
        /// The items, edges, and held tables to read again.
        public var rows: ChangedRows
        /// Read ``Queue/all()`` again.
        public var queue: Bool
        /// Read ``Items/views()`` again, set when this copy writes a view; a view another device writes arrives in
        /// `rows`.
        public var views: Bool
        /// Read ``WorkingCopy/catalog`` again, and the items you show.
        ///
        /// A type says which of its fields are an item's ``Item/title`` and ``Item/body``, so a change to the catalog can
        /// change them on items that `rows` doesn't name.
        public var catalog: Bool

        public init(rows: ChangedRows = ChangedRows(), queue: Bool = false, views: Bool = false, catalog: Bool = false)
        {
            self.rows = rows
            self.queue = queue
            self.views = views
            self.catalog = catalog
        }

        public var isEmpty: Bool { rows.isEmpty && !queue && !views && !catalog }
    }

    /// Nothing to read again; the update only says something else, such as a new ``CopyUpdate/connection``.
    public var isEmpty: Bool {
        switch self {
        case .everything: false
        case .parts(let parts): parts.isEmpty
        }
    }
}

/// One update ``WorkingCopy/updates()`` delivers: what to read again, and the copy's state as the update was made.
public struct CopyUpdate: Sendable, Hashable {
    /// What changed since the update before.
    public var reread: Reread
    public var connection: CopyConnection
    /// `nil` unless a hydration or a ``WorkingCopy/downloadAgain()`` runs.
    public var fill: FillProgress?
    /// As ``Status/lastSynced`` says.
    public var lastSynced: Date?

    public init(reread: Reread, connection: CopyConnection, fill: FillProgress? = nil, lastSynced: Date? = nil) {
        self.reread = reread
        self.connection = connection
        self.fill = fill
        self.lastSynced = lastSynced
    }
}

/// The updates ``WorkingCopy/updates()`` hands out.
///
/// Iterate it once.
public struct CopyUpdates: AsyncSequence, Sendable {
    public typealias Element = CopyUpdate
    public typealias Failure = Never

    let lifecycle: Lifecycle
    let id: UUID
    let signals: AsyncStream<Void>

    public func makeAsyncIterator() -> Iterator {
        Iterator(lifecycle: lifecycle, id: id, signals: signals.makeAsyncIterator())
    }

    public struct Iterator: AsyncIteratorProtocol {
        public typealias Element = CopyUpdate
        public typealias Failure = Never

        let lifecycle: Lifecycle
        let id: UUID
        var signals: AsyncStream<Void>.AsyncIterator

        public mutating func next() async -> CopyUpdate? {
            while await signals.next() != nil {
                switch await lifecycle.take(id) {
                case .finished: return nil
                case .nothing: continue
                case .update(let update): return update
                }
            }
            return nil
        }
    }
}

// Holds one stream of the feed while any update sequence is held, so the core follows the server, and hears the
// copy's own announcements apart from that stream. The core waits out network and server failures itself; a follow
// it stopped, a stream it ended on a fault and a drain that left writes undelivered are retried here.
final class Lifecycle: Sendable {
    struct Pace: Sendable {
        /// The first wait after a failure that may mend itself, doubling up to `most`.
        var first: Duration
        var most: Duration
        /// A follow that ran this long since it last failed starts its waits again from `first`.
        var settle: Duration
        /// The wait after a failure that may not mend itself.
        var slow: Duration
        var synced: Duration
        var progress: Duration
        var betweenUpdates: Duration

        static let standard = Pace(
            first: .seconds(5), most: .seconds(300), settle: .seconds(300), slow: .seconds(300), synced: .seconds(30),
            progress: .milliseconds(500), betweenUpdates: .milliseconds(100))
    }

    static let rowLimit = 1_000
    static let longestWait: Duration = .seconds(3600)

    enum Take {
        case finished
        case nothing
        case update(CopyUpdate)
    }

    private struct Pending {
        var everything = false
        var rows = false
        var queue = false
        var views = false
        var catalog = false
        var synced = false
    }

    private struct Consumer {
        let signal: AsyncStream<Void>.Continuation
        var pending: Pending
        var cursor: ChangeCursor?
        var told: CopyUpdate?
        var restUntil = Duration.zero
        var rest: Task<Void, Never>?
        var finished = false
        #if DEBUG
        var scripted: [CopyUpdate] = []
        #endif
    }

    private enum Failure {
        case ignored
        case keyRefused
        case needsHydration
        case offline
        case stopped
    }

    private struct State {
        var consumers: [UUID: Consumer] = [:]
        var connection = CopyConnection.connecting
        var fill: FillProgress?
        var lastSynced: Date?
        var syncedReadAt: Duration?
        // `syncs` moves each time the sync time may have, and `syncsRead` is the value `lastSynced` was read for.
        var syncs = 0
        var syncsRead = 0
        var syncRead: (syncs: Int, task: Task<Date??, Never>)?
        var closed = false
        // At least one consumer is held, so the lifecycle holds a stream of the feed.
        var active = false
        // `run` moves each time the lifecycle starts or stops; `epoch` also moves with every key change; `keyEpoch`
        // only with a key change. A result carrying an older value is ignored.
        var run = 0
        var epoch = 0
        var keyEpoch = 0
        // Only a catch-up or a hydration that succeeds may show the copy following again; a server event, a status
        // read or a failure that may mend itself never clears it.
        var mustPull = false
        // The copy needs a hydration whatever it shows: a failure that may mend itself shows it `.offline`.
        var needsHydration = false
        // Why the copy last needed a hydration, so the end of an `.offline` wait can say it again.
        var needed: MarfaError?
        // Lets a first status read and a refused drain tell that a pull completed since they began.
        var pulls = 0
        // The stream held or being taken, so no second one is taken beside it.
        var streamClaim: UUID?
        // `streamsLetGo` counts claimed streams that ended; `claimLetGo` is its value when the current claim ended.
        var streamsLetGo = 0
        var claimLetGo: Int?
        var stream: Task<Void, Never>?
        var retry: Task<Void, Never>?
        var drainRetry: Task<Void, Never>?
        var progress: Task<Void, Never>?
        var attempts = 0
        var drainAttempts = 0
        var followingSince: Duration?
        var keyChanging = false
        var fills = 0
        var signals: [AsyncStream<Void>.Continuation] = []
        var canceled: [Task<Void, Never>] = []

        var keyRefused: Bool {
            if case .keyRefused = connection { true } else { false }
        }
    }

    private let holder: CoreHolder
    private let feed: Feed
    private let hasServer: Bool
    private let pace: Pace
    private let clock: Feed.RefillClock
    private let state = Mutex(State())
    private let keyChanging = Mutex<(@Sendable () -> Void)?>(nil)

    #if DEBUG
    // Hooks that let a test hold the moment named: after a run starts, when a drain's result arrives, and when a
    // leased drain asks for its key.
    let started = Mutex<(@Sendable () -> Void)?>(nil)
    let reporting = Mutex<(@Sendable () -> Void)?>(nil)
    let leasing = Mutex<(@Sendable () -> Void)?>(nil)
    #endif

    init(holder: CoreHolder, feed: Feed, hasServer: Bool, pace: Pace, clock: Feed.RefillClock) {
        self.holder = holder
        self.feed = feed
        self.hasServer = hasServer
        self.pace = pace
        self.clock = clock
        feed.observe { [weak self] event in
            switch event {
            case .fillBegan(let byRefill): self?.fillBegan(byRefill: byRefill)
            case .fillEnded: self?.fillEnded()
            case .refillFailed(let error): self?.refillFailed(error)
            case .announced(let change): self?.heard(change)
            }
        }
    }

    // Signals and cancels what `body` queued only after the lock is released.
    private func locked<T: Sendable>(_ body: (inout State) throws -> T) rethrows -> T {
        let (result, signals, canceled) = try state.withLock {
            state -> (T, [AsyncStream<Void>.Continuation], [Task<Void, Never>]) in
            let result = try body(&state)
            return (result, state.signals.drain(), state.canceled.drain())
        }
        for task in canceled { task.cancel() }
        for signal in signals { signal.yield() }
        return result
    }

    // MARK: Consumers

    func updates() -> CopyUpdates {
        let (signals, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.leave(id) }
        let follows = self.follows
        let starts = locked { state -> (run: Int, epoch: Int, claim: UUID?)? in
            // The followers marked at the last sync may still rest, so its time may not be read yet.
            let synced = state.syncsRead != state.syncs
            state.consumers[id] = Consumer(
                signal: continuation, pending: Pending(everything: true, synced: synced))
            state.signals.append(continuation)
            guard !state.closed, !state.active else { return nil }
            state.active = true
            state.run += 1
            state.epoch += 1
            state.attempts = 0
            state.drainAttempts = 0
            state.followingSince = nil
            state.mustPull = false
            state.needsHydration = false
            state.needed = nil
            // A refused key outlives the sequences.
            if !state.keyRefused { state.connection = follows ? .connecting : .local }
            if state.fills > 0 { startProgress(&state) }
            return (state.run, state.epoch, claimStream(&state))
        }
        if let starts {
            #if DEBUG
            started.withLock { $0 }?()
            #endif
            start(run: starts.run, epoch: starts.epoch, claim: starts.claim)
        }
        return CopyUpdates(lifecycle: self, id: id, signals: signals)
    }

    // During a key change it is a value no result matches, since the call then leases the old core.
    var keyEpoch: Int { state.withLock { $0.keyChanging ? -1 : $0.keyEpoch } }

    // Read under a lease: `keyReplaced()` runs after the old core's leases end and before any lease on the new core
    // begins, so this holds the key epoch of the core the call runs on, however late it is read.
    var leased: (keyEpoch: Int, pulls: Int) {
        #if DEBUG
        leasing.withLock { $0 }?()
        #endif
        return state.withLock { ($0.keyEpoch, $0.pulls) }
    }

    var connection: CopyConnection { state.withLock { $0.connection } }

    var needsHydration: Bool { state.withLock { $0.needsHydration } }

    #if DEBUG
    func script(_ update: CopyUpdate) {
        locked { state in
            guard !state.closed else { return }
            state.connection = update.connection
            state.fill = update.fill
            state.lastSynced = update.lastSynced
            for (id, var consumer) in state.consumers where !consumer.finished {
                consumer.scripted.append(update)
                state.signals.append(consumer.signal)
                state.consumers[id] = consumer
            }
        }
    }

    func whileLocked(_ body: () -> Void) { state.withLock { _ in body() } }
    #endif

    private func leave(_ id: UUID) {
        locked { state in
            if let rest = state.consumers.removeValue(forKey: id)?.rest { state.canceled.append(rest) }
            guard state.consumers.isEmpty, state.active else { return }
            state.active = false
            state.run += 1
            state.epoch += 1
            stopWork(&state)
        }
    }

    private func stopWork(_ state: inout State) {
        state.canceled += [state.stream, state.retry, state.drainRetry, state.progress].compactMap { $0 }
        state.stream = nil
        state.retry = nil
        state.drainRetry = nil
        state.progress = nil
        state.streamClaim = nil
        state.claimLetGo = nil
    }

    func take(_ id: UUID) async -> Take {
        enum Claim {
            case finished
            case resting
            case closed(CopyUpdate)
            case scripted(CopyUpdate)
            case read(Pending, ChangeCursor?, CopyUpdate)
        }
        let claim = locked { state -> Claim in
            guard var consumer = state.consumers[id], !consumer.finished else { return .finished }
            if state.closed {
                consumer.finished = true
                state.signals.append(consumer.signal)
                state.consumers[id] = consumer
                let reread: Reread = consumer.told == nil ? .everything : .parts(Reread.Parts())
                return .closed(CopyUpdate(reread: reread, connection: .closed, lastSynced: state.lastSynced))
            }
            #if DEBUG
            if !consumer.scripted.isEmpty {
                let update = consumer.scripted.removeFirst()
                consumer.told = update
                state.signals.append(consumer.signal)
                state.consumers[id] = consumer
                return .scripted(update)
            }
            #endif
            let rest = consumer.restUntil - clock.now
            if rest > .zero {
                if consumer.rest == nil { consumer.rest = wake(id, after: rest) }
                state.consumers[id] = consumer
                return .resting
            }
            let pending = consumer.pending
            consumer.pending = Pending()
            state.consumers[id] = consumer
            // Taken with the marks, so an update never tells a state ahead of the changes it names.
            let told = CopyUpdate(
                reread: .everything, connection: state.connection, fill: state.fill, lastSynced: state.lastSynced)
            return .read(pending, consumer.cursor, told)
        }
        let (pending, cursor, claimed): (Pending, ChangeCursor?, CopyUpdate)
        switch claim {
        case .finished: return .finished
        case .resting: return .nothing
        case .closed(let update), .scripted(let update): return .update(update)
        case .read(let marks, let held, let state): (pending, cursor, claimed) = (marks, held, state)
        }
        // A read before the reader has its place in the watch could miss a save.
        if reads { await feed.untilPlaced() }

        var reread = Reread.parts(
            Reread.Parts(queue: pending.queue, views: pending.views, catalog: pending.catalog))
        var next = cursor
        if pending.everything {
            reread = .everything
            next = try? await Self.changes(holder, since: nil, most: 1).next
        } else if pending.rows {
            switch try? await Self.changes(holder, since: cursor, most: Self.rowLimit) {
            case .named(let rows, let after)?:
                if case .parts(var parts) = reread {
                    parts.rows = rows
                    reread = .parts(parts)
                }
                next = after
            case .everything(let after)?:
                reread = .everything
                next = after
            case nil:
                // A copy that is filling or stale names nothing until a hydration completes.
                reread = .everything
                next = nil
            }
        }
        let synced = pending.synced ? await readLastSynced() : nil

        return locked { state -> Take in
            guard var consumer = state.consumers[id], !consumer.finished else { return .finished }
            consumer.cursor = next
            let update = CopyUpdate(
                reread: reread, connection: claimed.connection, fill: claimed.fill,
                lastSynced: synced ?? claimed.lastSynced)
            let told = consumer.told
            if reread.isEmpty, let told, told.connection == update.connection, told.fill == update.fill,
                told.lastSynced == update.lastSynced
            {
                state.consumers[id] = consumer
                return .nothing
            }
            consumer.told = update
            consumer.restUntil = clock.now + pace.betweenUpdates
            state.consumers[id] = consumer
            return .update(update)
        }
    }

    // The core counts every item to answer a status, so one read serves every consumer told of the same sync. A read
    // that failed answers `nil` and is not kept.
    private func readLastSynced() async -> Date?? {
        let (known, reading) = locked { state -> (Date??, Task<Date??, Never>?) in
            if state.syncsRead == state.syncs { return (.some(state.lastSynced), nil) }
            let syncs = state.syncs
            if let reading = state.syncRead, reading.syncs == syncs { return (nil, reading.task) }
            let reading = Task { [self] in
                let status = try? await holder.run { core in Status(try core.status()) }
                return locked { state -> Date?? in
                    if state.syncRead?.syncs == syncs { state.syncRead = nil }
                    guard let status else { return nil }
                    if syncs > state.syncsRead { (state.syncsRead, state.lastSynced) = (syncs, status.lastSynced) }
                    return .some(status.lastSynced)
                }
            }
            state.syncRead = (syncs, reading)
            return (nil, reading)
        }
        guard let reading else { return known }
        return await reading.value
    }

    // The signal of a change that came during the rest is spent by then, so the consumer is signaled again.
    private func wake(_ id: UUID, after rest: Duration) -> Task<Void, Never> {
        Task { [weak self, clock] in
            do { try await clock.sleep(for: rest) } catch { return }
            self?.locked { state in
                guard var consumer = state.consumers[id] else { return }
                consumer.rest = nil
                state.signals.append(consumer.signal)
                state.consumers[id] = consumer
            }
        }
    }

    private static func changes(_ holder: CoreHolder, since cursor: ChangeCursor?, most: Int) async throws
        -> CopyChanges
    {
        try await CopyChanges.read(holder, since: cursor, most: most)
    }

    private func mark(_ state: inout State, _ change: (inout Pending) -> Void) {
        for (id, var consumer) in state.consumers {
            change(&consumer.pending)
            state.signals.append(consumer.signal)
            state.consumers[id] = consumer
        }
    }

    private func set(_ state: inout State, _ connection: CopyConnection) {
        guard state.connection != connection else { return }
        if connection == .following {
            guard !state.mustPull else { return }
            state.followingSince = clock.now
        }
        if case .needsHydration(let reason) = connection {
            state.needsHydration = true
            state.needed = reason
            // Told even where the last update said the same: a driver that asked in between found no need, and waits to
            // hear of one.
            for id in state.consumers.keys { state.consumers[id]?.told = nil }
        }
        state.connection = connection
        mark(&state) { _ in }
    }

    // MARK: Running

    private func start(run: Int, epoch: Int, claim: UUID?) {
        if let claim { takeStream(run, claim) }
        guard follows else { return }
        Task { [weak self] in await self?.begin(epoch) }
    }

    private var follows: Bool { hasServer && holder.handle == .writer }

    private var reads: Bool { holder.handle == .reader }

    // A pull that began after the claimed stream ended (`began` is `streamsLetGo()` read before it) takes the claim:
    // that stream's task may not have read its stop yet, which would show the copy stopped with no stream after the
    // pull succeeded.
    private func claimStream(_ state: inout State, began: Int? = nil) -> UUID? {
        if state.streamClaim != nil {
            guard let letGo = state.claimLetGo, let began, letGo <= began else { return nil }
        }
        let claim = UUID()
        state.streamClaim = claim
        state.claimLetGo = nil
        return claim
    }

    func streamsLetGo() -> Int { locked { $0.streamsLetGo } }

    private func letGo(_ claim: UUID) {
        locked { state in
            guard state.streamClaim == claim, state.claimLetGo == nil else { return }
            state.streamsLetGo += 1
            state.claimLetGo = state.streamsLetGo
        }
    }

    // Says whether the core gave the stream a place, or will once a key change ends.
    @discardableResult
    private func takeStream(_ run: Int, _ claim: UUID) -> Bool {
        let (stream, continuation) = AsyncStream<Feed.Told>.makeStream()
        // Noted before the feed lets the stream go, so a later pull sees it ended.
        continuation.onTermination = { [feed, weak self] _ in
            self?.letGo(claim)
            feed.remove(claim)
        }
        let task = Task { [weak self] in
            for await told in stream {
                self?.heard(told.change, run: run, claim: claim, suspensions: told.suspensions)
            }
            self?.streamEnded(claim)
        }
        let taken = locked { state -> Bool in
            guard state.active, state.run == run, state.streamClaim == claim else { return false }
            state.stream = task
            return true
        }
        guard taken else {
            task.cancel()
            continuation.finish()
            return false
        }
        return feed.add(.init(continuation), as: claim, announced: false, tellsSave: false) != nil && feed.holds(claim)
    }

    private func begin(_ epoch: Int) async {
        let (seen, refused) = locked { ($0.pulls, $0.keyRefused) }
        if refused { return }
        let hydration = try? await holder.run { core in Hydration(try core.status().hydration) }
        switch hydration {
        case .never?, .inProgress?, .expired?:
            // A pull that succeeded since the read knows more.
            locked { state in
                guard state.epoch == epoch, state.pulls == seen else { return }
                state.mustPull = true
                switch state.connection {
                case .connecting:
                    set(&state, .needsHydration(nil))
                case .offline:
                    cancelRetry(&state)
                    set(&state, .needsHydration(nil))
                case .stopped(let error):
                    cancelRetry(&state)
                    set(&state, .needsHydration(error))
                default:
                    return
                }
            }
        default:
            await pull(epoch)
        }
    }

    private func pull(_ epoch: Int) async {
        let began = streamsLetGo()
        // Told inside the copy's turn, so a call that waited for this pull is reported after it.
        _ = try? await caughtUp(holder, feed) { [self] outcome in
            switch outcome {
            case .success: pulled(epoch: epoch, began: began)
            case .failure(let error): failed(error, epoch: epoch)
            }
        }
    }

    // `epoch` is `nil` for the app's own call, which gives `keyEpoch` read when the call began.
    func pulled(epoch: Int? = nil, keyEpoch: Int? = nil, began: Int? = nil) {
        let retake = locked { state -> (run: Int, claim: UUID)? in
            state.syncs += 1
            guard state.active, !state.closed, !state.keyChanging, epoch == nil || epoch == state.epoch,
                keyEpoch == nil || keyEpoch == state.keyEpoch, state.connection != .local
            else { return nil }
            if let retry = state.retry { state.canceled.append(retry) }
            state.retry = nil
            state.mustPull = false
            state.needsHydration = false
            state.pulls += 1
            set(&state, .following)
            mark(&state) { $0.synced = true }
            return claimStream(&state, began: began).map { (state.run, $0) }
        }
        if let retake { takeStream(retake.run, retake.claim) }
    }

    // The app's own call (`epoch` is `nil`) counts as the follow for every error that proves something of the
    // server or the copy. A stop told by a stream of `claim` is ignored once another stream is claimed, since a pull
    // may have succeeded and taken one after the stop was heard. A call that began under an earlier key (`keyEpoch`)
    // changes nothing, a refusal of the old key included.
    func failed(_ error: any Error, epoch: Int? = nil, keyEpoch: Int? = nil, claim: UUID? = nil) {
        let error = error as? MarfaError ?? .store(message: "\(error)")
        locked { state in
            guard !state.closed, !state.keyChanging, epoch == nil || epoch == state.epoch,
                keyEpoch == nil || keyEpoch == state.keyEpoch, claim == nil || state.streamClaim == claim
            else { return }
            guard state.active else {
                // The next sequence starts from this, so a refusal met while none is held is still told.
                if epoch == nil, follows, error.isKeyRefusal { state.connection = .keyRefused(error) }
                return
            }
            guard follows else {
                // Only a reader's watch, ended on a fault, fails here.
                guard epoch != nil, reads, Self.failure(error) != .ignored else { return }
                set(&state, .stopped(error))
                scheduleRetake(&state, after: backoff(&state, retryAfter: Self.retryAfter(error)))
                return
            }
            if epoch == nil, Self.causedByCaller(error) { return }
            // The core's stream, finding the copy the refusal expired, fails for that instead.
            if state.keyRefused { return }
            switch Self.failure(error) {
            case .ignored:
                return
            case .keyRefused:
                cancelRetry(&state)
                set(&state, .keyRefused(error))
            case .needsHydration:
                state.mustPull = true
                cancelRetry(&state)
                set(&state, .needsHydration(error))
            case .offline:
                if state.mustPull, !state.needsHydration {
                    switch state.connection {
                    case .offline, .connecting:
                        break
                    default:
                        // A failure that may mend itself keeps showing why the copy stopped; the slow retry this one
                        // ended is asked again.
                        if case .stopped = state.connection, state.retry == nil {
                            schedulePull(&state, after: max(pace.slow, Self.retryAfter(error)))
                        }
                        return
                    }
                }
                set(&state, .offline(error))
                schedulePull(&state, after: backoff(&state, retryAfter: Self.retryAfter(error)))
            case .stopped:
                state.mustPull = true
                if epoch == nil, state.needsHydration {
                    set(&state, .needsHydration(error))
                    return
                }
                set(&state, .stopped(error))
                state.followingSince = nil
                schedulePull(&state, after: max(pace.slow, Self.retryAfter(error)))
            }
        }
    }

    private static func failure(_ error: MarfaError) -> Failure {
        if error.isKeyRefusal { return .keyRefused }
        if error.isHydrationNeeded { return .needsHydration }
        switch error {
        case .canceled, .closed, .keyChanging: return .ignored
        default: return error.isTransient ? .offline : .stopped
        }
    }

    private static func causedByCaller(_ error: MarfaError) -> Bool {
        switch error {
        case .invalid, .unknownType, .validation: true
        default: false
        }
    }

    private static func retryAfter(_ error: MarfaError) -> Duration {
        guard case .rateLimited(_, _, let seconds?, _) = error else { return .zero }
        return min(.seconds(seconds), longestWait)
    }

    private func backoff(_ state: inout State, retryAfter: Duration) -> Duration {
        if let since = state.followingSince, clock.now - since >= pace.settle { state.attempts = 0 }
        state.followingSince = nil
        let wait = min(pace.first * (1 << min(state.attempts, 30)), pace.most)
        state.attempts += 1
        return max(wait, retryAfter)
    }

    private func cancelRetry(_ state: inout State) {
        if let retry = state.retry { state.canceled.append(retry) }
        state.retry = nil
    }

    private func schedulePull(_ state: inout State, after wait: Duration) {
        cancelRetry(&state)
        let epoch = state.epoch
        state.retry = Task { [weak self, clock] in
            do { try await clock.sleep(for: wait) } catch { return }
            guard let self, self.claimRetry(epoch) else { return }
            await self.pull(epoch)
        }
    }

    private func scheduleRetake(_ state: inout State, after wait: Duration) {
        cancelRetry(&state)
        let (run, epoch) = (state.run, state.epoch)
        state.retry = Task { [weak self, clock] in
            do { try await clock.sleep(for: wait) } catch { return }
            guard let self, let claim = self.claimRetake(epoch), self.takeStream(run, claim) else { return }
            await self.feed.untilPlaced()
            guard self.feed.holds(claim) else { return }
            self.locked { state in
                guard state.active, state.run == run, state.streamClaim == claim else { return }
                state.followingSince = clock.now
                set(&state, .local)
                // A save made while no stream was held went unseen.
                mark(&state) { $0.everything = true }
            }
        }
    }

    // Clears `retry` so a success the pull reports does not cancel the task that runs it. A catch-up on a copy that
    // needs a hydration only fails, so such a copy goes back to `.needsHydration` with its reason instead.
    private func claimRetry(_ epoch: Int) -> Bool {
        locked { state in
            guard state.epoch == epoch, state.active, !state.closed else { return false }
            state.retry = nil
            guard state.needsHydration, case .offline = state.connection else { return true }
            set(&state, .needsHydration(state.needed))
            return false
        }
    }

    private func claimRetake(_ epoch: Int) -> UUID? {
        locked { state in
            guard state.epoch == epoch, state.active, !state.closed else { return nil }
            state.retry = nil
            return claimStream(&state)
        }
    }

    // A change told before a key change that has since begun still names rows to read again, but its word on the
    // connection is dropped (`suspensions` is `Feed.suspensionCount` when the core told it).
    private func heard(_ change: Change, run: Int? = nil, claim: UUID? = nil, suspensions: Int? = nil) {
        var pulled = false
        var failure: MarfaError?
        var drain: Result<DrainReport, MarfaError>?
        let epoch = locked { state -> Int? in
            guard run == nil || state.run == run, claim == nil || state.streamClaim == claim, state.active else {
                return nil
            }
            // Asked under the lock, so no key change lands between the answer and what is done with it.
            let stale = suspensions.map { state.keyChanging || $0 != feed.suspensionCount } ?? false
            switch change.origin {
            case .local, .answered:
                mark(&state) {
                    $0.rows = true
                    $0.queue = true
                }
            case .server:
                let now = clock.now
                let synced = state.syncedReadAt.map { now - $0 >= pace.synced } ?? true
                if synced {
                    state.syncedReadAt = now
                    state.syncs += 1
                }
                mark(&state) {
                    $0.rows = true
                    if synced { $0.synced = true }
                }
                if !stale { reached(&state) }
            case .serverReachable:
                if !stale { reached(&state) }
            case .serverUnreachable(let error):
                switch state.connection {
                case .following, .connecting, .offline: if !stale { set(&state, .offline(error)) }
                default: break
                }
            case .queueDrained(let report):
                mark(&state) {
                    $0.rows = true
                    $0.queue = true
                }
                if !stale { drain = .success(report) }
            case .queueNotDrained(let error):
                mark(&state) { $0.queue = true }
                if !stale { drain = .failure(error) }
            case .saved:
                mark(&state) { $0.everything = true }
            case .stopped(let error):
                if !stale { failure = error }
            case .refreshed(let refresh):
                switch refresh {
                case .hydrated:
                    mark(&state) { $0.everything = true }
                    pulled = true
                case .unfinished:
                    mark(&state) { $0.everything = true }
                case .caughtUp:
                    mark(&state) {
                        $0.rows = true
                        $0.synced = true
                    }
                case .drained, .withdrawn:
                    mark(&state) {
                        $0.rows = true
                        $0.queue = true
                    }
                case .forgotten:
                    mark(&state) { $0.queue = true }
                case .pinned, .unpinned, .purged, .trashed, .folderWritten, .tables:
                    mark(&state) { $0.rows = true }
                case .viewWritten:
                    mark(&state) { $0.views = true }
                case .catalog:
                    mark(&state) { $0.catalog = true }
                }
            }
            return state.epoch
        }
        guard let epoch else { return }
        if pulled { self.pulled(epoch: epoch) }
        if let failure { failed(failure, epoch: epoch, claim: claim) }
        switch drain {
        case .success(let report): drained(report, epoch: epoch)
        case .failure(let error): drainFailed(error, epoch: epoch)
        case nil: break
        }
    }

    private func reached(_ state: inout State) {
        switch state.connection {
        case .offline, .connecting: set(&state, .following)
        default: break
        }
    }

    private func streamEnded(_ claim: UUID) {
        locked { state in
            guard state.streamClaim == claim else { return }
            state.stream = nil
            state.streamClaim = nil
            guard state.active, !state.closed, !state.keyChanging, state.retry == nil else { return }
            guard follows else {
                if reads { scheduleRetake(&state, after: backoff(&state, retryAfter: .zero)) }
                return
            }
            switch state.connection {
            case .following, .connecting, .offline:
                set(&state, .connecting)
                schedulePull(&state, after: backoff(&state, retryAfter: .zero))
            default:
                return
            }
        }
    }

    // MARK: Draining

    // A drain that began under an earlier key or in an earlier run says nothing of the copy the key opened.
    func drained(_ report: DrainReport, epoch: Int? = nil, keyEpoch: Int? = nil) {
        #if DEBUG
        reporting.withLock { $0 }?()
        #endif
        locked { state in
            guard state.active, !state.closed, !state.keyChanging, state.connection != .local,
                epoch == nil || epoch == state.epoch, keyEpoch == nil || keyEpoch == state.keyEpoch
            else { return }
            if let stopped = report.stopped {
                cancelDrain(&state)
                cancelRetry(&state)
                let refusal = MarfaError.unauthorized(
                    code: stopped, message: "The server refused the key the queue was sent with.", server: nil)
                set(&state, .keyRefused(refusal))
                return
            }
            guard report.undelivered > 0 else {
                state.drainAttempts = 0
                return
            }
            scheduleDrain(&state, retryAfter: report.retryAfterSeconds.map { min(.seconds($0), Self.longestWait) })
        }
    }

    func drainFailed(_ error: any Error, epoch: Int? = nil, keyEpoch: Int? = nil, pulls: Int? = nil) {
        guard let error = error as? MarfaError else { return }
        #if DEBUG
        reporting.withLock { $0 }?()
        #endif
        locked { state in
            guard state.active, !state.closed, !state.keyChanging, state.connection != .local,
                epoch == nil || epoch == state.epoch, keyEpoch == nil || keyEpoch == state.keyEpoch, !state.keyRefused
            else { return }
            if error.isKeyRefusal {
                cancelDrain(&state)
                cancelRetry(&state)
                set(&state, .keyRefused(error))
            } else if error.isHydrationNeeded {
                // A refusal newer than the pull is dropped too: the core's stream, which each pull reopens, tells it.
                guard pulls == nil || pulls == state.pulls else { return }
                // A fill that runs makes the copy refuse the queue, and its end says whether the copy is whole.
                if state.fills > 0, state.connection == .following {
                    scheduleDrain(&state, retryAfter: nil)
                    return
                }
                state.mustPull = true
                cancelDrain(&state)
                cancelRetry(&state)
                set(&state, .needsHydration(error))
            } else if error.isTransient || error.isRenewalRefused {
                scheduleDrain(&state, retryAfter: Self.retryAfter(error))
            }
        }
    }

    private func cancelDrain(_ state: inout State) {
        if let drain = state.drainRetry { state.canceled.append(drain) }
        state.drainRetry = nil
    }

    private func scheduleDrain(_ state: inout State, retryAfter: Duration?) {
        guard state.connection == .following else { return }
        cancelDrain(&state)
        let wait = max(min(pace.first * (1 << min(state.drainAttempts, 30)), pace.most), retryAfter ?? .zero)
        state.drainAttempts += 1
        let epoch = state.epoch
        state.drainRetry = Task { [weak self, clock, holder, feed] in
            do { try await clock.sleep(for: wait) } catch { return }
            guard let self else { return }
            let runs = self.locked { state -> Bool in
                guard state.epoch == epoch, state.active, !state.closed, state.connection == .following else {
                    return false
                }
                state.drainRetry = nil
                return true
            }
            guard runs else { return }
            _ = try? await drainQueue(holder, feed, reporting: self, epoch: epoch)
        }
    }

    // MARK: Key changes and closing

    // Run once the copy refuses calls for a new key, which waits for the calls already running.
    func onKeyChange(_ hook: @escaping @Sendable () -> Void) { keyChanging.withLock { $0 = hook } }

    func keyWillChange() {
        locked { state in
            state.keyChanging = true
            state.epoch += 1
            cancelRetry(&state)
            cancelDrain(&state)
        }
        keyChanging.withLock { $0 }?()
    }

    func keyReplaced() {
        locked { $0.keyEpoch += 1 }
    }

    // `replaced` is false when the change failed, so the old key is still the copy's, refused or not.
    func keyChanged(replaced: Bool) {
        let epoch = locked { state -> Int? in
            state.keyChanging = false
            if state.keyRefused, !replaced { return nil }
            guard !state.closed else { return nil }
            guard state.active else {
                // The next sequence starts from this, and the new key is not the refused one.
                if state.keyRefused { state.connection = .connecting }
                return nil
            }
            guard follows else {
                set(&state, .local)
                return nil
            }
            state.attempts = 0
            state.drainAttempts = 0
            state.followingSince = nil
            state.mustPull = false
            state.needsHydration = false
            set(&state, .connecting)
            return state.epoch
        }
        guard let epoch else { return }
        Task { [weak self] in await self?.pull(epoch) }
    }

    func close() {
        locked { state in
            guard !state.closed else { return }
            state.closed = true
            state.active = false
            state.run += 1
            state.epoch += 1
            stopWork(&state)
            state.connection = .closed
            mark(&state) { _ in }
        }
    }

    // MARK: Hydration progress

    private func fillBegan(byRefill: Bool) {
        locked { state in
            state.fills += 1
            guard state.active else { return }
            if byRefill {
                switch state.connection {
                case .following, .offline: set(&state, .connecting)
                default: break
                }
            }
            startProgress(&state)
        }
    }

    private func refillFailed(_ error: MarfaError) {
        locked { state in
            guard state.active, !state.closed, !state.keyChanging else { return }
            switch state.connection {
            case .following, .connecting, .offline: set(&state, .offline(error))
            default: break
            }
        }
    }

    private func fillEnded() {
        locked { state in
            state.fills = max(state.fills - 1, 0)
            guard state.fills == 0 else { return }
            if let progress = state.progress { state.canceled.append(progress) }
            state.progress = nil
            guard state.fill != nil else { return }
            state.fill = nil
            mark(&state) { _ in }
        }
    }

    private func startProgress(_ state: inout State) {
        guard state.progress == nil else { return }
        let run = state.run
        state.progress = Task { [weak self, clock, holder, pace] in
            while !Task.isCancelled {
                if let status = try? await holder.run({ core in try core.status() }) {
                    let progress = FillProgress(listed: status.itemsListed ?? 0, expected: status.itemsExpected)
                    guard let self else { return }
                    let goesOn = self.locked { state -> Bool in
                        guard state.run == run, state.active, state.fills > 0 else { return false }
                        guard progress != state.fill else { return true }
                        let arrived = progress.listed != (state.fill?.listed ?? 0)
                        state.fill = progress
                        mark(&state) { if arrived { $0.everything = true } }
                        return true
                    }
                    guard goesOn else { return }
                }
                do { try await clock.sleep(for: pace.progress) } catch { return }
            }
        }
    }
}
