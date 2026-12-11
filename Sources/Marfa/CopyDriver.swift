import Foundation
import Synchronization

/// How many writes an app has not got to its server, as ``CopyDriver/counts`` tells it.
public struct SyncCounts: Sendable, Hashable {
    /// Writes with no answer yet, `waiting` ones included.
    public var unsent: Int
    /// The writes in `unsent` held behind another write; they go once that one is answered.
    public var waiting: Int
    /// Writes the server refused or blocked, and dead ones.
    ///
    /// They are not sent again until the app or the person acts.
    public var stuck: Int

    public init(unsent: Int = 0, waiting: Int = 0, stuck: Int = 0) {
        self.unsent = unsent
        self.waiting = waiting
        self.stuck = stuck
    }

    public static let none = SyncCounts()
}

/// What a ``CopyDriver`` fills the copy with when it needs a hydration.
public struct CopyHydration: Sendable, Hashable {
    public var types: [String]
    public var tier: SliceTier
    public var edgeTypes: [String]

    public init(types: [String], tier: SliceTier, edgeTypes: [String] = []) {
        self.types = types
        self.tier = tier
        self.edgeTypes = edgeTypes
    }
}

/// Keeps a ``WorkingCopy`` in step with its server for an app.
///
/// It hydrates when ``CopyConnection/needsHydration(_:)`` shows, waiting longer after each failure and never sooner
/// than a rate limit asks, and stops after a refused key until ``use(_:)`` gives the copy a new one.
///
/// It drains the queue a short while after the last write made through it and at once when a hydration it runs
/// succeeds, releases a write blocked on a spent key once, and catches up at once when the network path becomes
/// satisfied, when the Mac wakes, and on iOS when the app returns to the foreground.
///
/// Write through ``update(_:_:)``, ``updateAsRead(_:_:)`` and ``write(_:)``, and read through ``item(_:)``. Each call
/// queues its write on the copy at once, as the copy's own call does, so the queue holds every write the app has made
/// and a driver that is released loses none.
///
/// Each time it reads the queue, it clears the writes the server accepted, merged or conflicted, except those named
/// through ``writeKeepingAnswer(_:)`` or ``keepAnswers(for:)``. Refused, blocked and dead writes stay. It clears nothing
/// while signing out.
///
/// The driver holds one ``WorkingCopy/updates()`` sequence for as long as it lives, so the copy follows its server.
public final class CopyDriver: Sendable {
    /// The copy the driver keeps in step.
    public let copy: WorkingCopy

    struct Pace: Sendable {
        var drainDelay: Duration
        var firstHydrationWait: Duration
        var mostHydrationWait: Duration

        static let standard = Pace(
            drainDelay: .milliseconds(600), firstHydrationWait: .seconds(5), mostHydrationWait: .seconds(300))
    }

    private struct Hydrating {
        var running = false
        var held = false
        var attempts = 0
        var notBefore: Duration?
        var retry: Task<Void, Never>?
        var retryAt: Duration?
    }

    private struct Draining {
        var timer: Task<Void, Never>?
        var ticket = 0
        var running = false
        var again = false
    }

    private struct State {
        var counts = SyncCounts.none
        var countsRead = 0
        var countsShown = 0
        var countSinks: [UUID: AsyncStream<SyncCounts>.Continuation] = [:]
        var connection = CopyConnection.connecting
        var hydrating = Hydrating()
        var draining = Draining()
        var released: Set<String> = []
        var closing = false
        var closed = false
        var closeTask: Task<Void, Never>?
        var signingOut = false
        var savingText = 0
        var kept: [String: Int] = [:]
        var keptAnswered: Set<String> = []
        var naming = 0
        var catchingUp = false
        var following: Task<Void, Never>?
        var watchers: [PlatformWatch] = []
    }

    let hydration: CopyHydration
    let pace: Pace
    private let clock: Feed.RefillClock
    private let state = Mutex(State())

    /// Starts keeping `copy` in step, hydrating it as `hydration` says.
    public convenience init(copy: WorkingCopy, hydrating hydration: CopyHydration) {
        self.init(copy: copy, hydrating: hydration, pace: .standard, clock: .continuous, platform: .live)
    }

    init(
        copy: WorkingCopy, hydrating hydration: CopyHydration, pace: Pace, clock: Feed.RefillClock,
        platform: PlatformSignals
    ) {
        self.copy = copy
        self.hydration = hydration
        self.pace = pace
        self.clock = clock
        let updates = copy.updates()
        let following = Task { [weak self] in
            for await update in updates {
                guard let self else { return }
                await self.hear(update)
            }
        }
        let watchers = platform.start(self)
        state.withLock {
            $0.following = following
            $0.watchers = watchers
        }
    }

    deinit {
        state.withLock { state in
            state.following?.cancel()
            state.hydrating.retry?.cancel()
            state.draining.timer?.cancel()
            for watcher in state.watchers { watcher.stop() }
        }
    }

    // MARK: Counts

    /// The counts as they stand, updated before a call made through the driver returns.
    public var counts: SyncCounts { state.withLock { $0.counts } }

    /// The counts now and again each time they change.
    public func countChanges() -> AsyncStream<SyncCounts> {
        let (stream, continuation) = AsyncStream<SyncCounts>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { $0.countSinks[id] = nil }
        }
        let current = state.withLock { state -> SyncCounts in
            state.countSinks[id] = continuation
            return state.counts
        }
        continuation.yield(current)
        return stream
    }

    private func publish(_ counts: SyncCounts, in state: inout State) -> (
        SyncCounts, [AsyncStream<SyncCounts>.Continuation]
    )? {
        guard counts != state.counts else { return nil }
        state.counts = counts
        return (counts, Array(state.countSinks.values))
    }

    private func announce(_ published: (SyncCounts, [AsyncStream<SyncCounts>.Continuation])?) {
        guard let (counts, sinks) = published else { return }
        for sink in sinks { sink.yield(counts) }
    }

    @discardableResult
    private func readCounts() async -> [QueuedWrite]? {
        let ticket = state.withLock { state -> Int in
            state.countsRead += 1
            return state.countsRead
        }
        guard let writes = try? await copy.queue.all() else { return nil }
        var queued = SyncCounts()
        for write in writes {
            switch write.verdict {
            case nil:
                queued.unsent += 1
                if write.waiting { queued.waiting += 1 }
            case .accepted?, .merged?, .conflicted?: break
            case .refused?, .blocked?, .dead?: queued.stuck += 1
            }
        }
        let published = state.withLock { state -> (SyncCounts, [AsyncStream<SyncCounts>.Continuation])? in
            guard ticket > state.countsShown else { return nil }
            state.countsShown = ticket
            return publish(queued, in: &state)
        }
        announce(published)
        let clearing = state.withLock { state -> [String] in
            var clearing: [String] = []
            for write in writes where Self.isFinished(write) {
                if state.kept[write.id] != nil {
                    state.keptAnswered.insert(write.id)
                } else {
                    clearing.append(write.id)
                }
            }
            return Self.mayClear(state) ? clearing : []
        }
        if !clearing.isEmpty { _ = try? await copy.queue.forgetAnswered(ids: clearing) }
        return writes
    }

    // MARK: Answers

    /// Runs a write as ``write(_:)`` does, and keeps its answer in the queue until ``stopKeepingAnswers(for:)``.
    ///
    /// The write is named before the driver can clear it, however soon a drain answers it.
    public func writeKeepingAnswer(_ body: @Sendable (WorkingCopy) async throws -> QueuedWrite) async throws
        -> QueuedWrite
    {
        try state.withLock { state in
            try Self.refusal(of: state)
            state.naming += 1
        }
        let written: QueuedWrite
        do {
            written = try await body(copy)
        } catch {
            state.withLock { $0.naming -= 1 }
            throw error
        }
        // Named in the same step that ends the pause, so no read between the write and its name can clear it.
        state.withLock { state in
            state.naming -= 1
            state.kept[written.id, default: 0] += 1
        }
        await wrote()
        return written
    }

    /// Keeps the answers of these writes in the queue until ``stopKeepingAnswers(for:)``.
    ///
    /// An answer the driver has already cleared is not brought back, so name a write as it is made with
    /// ``writeKeepingAnswer(_:)``. Each call is undone by one call to ``stopKeepingAnswers(for:)``.
    public func keepAnswers(for ids: some Sequence<String>) {
        state.withLock { state in
            for id in ids { state.kept[id, default: 0] += 1 }
        }
    }

    /// Undoes one ``keepAnswers(for:)`` or ``writeKeepingAnswer(_:)`` for each write, and clears the answered ones no
    /// call still keeps.
    public func stopKeepingAnswers(for ids: some Sequence<String>) async {
        let clearing = state.withLock { state -> [String] in
            var freed: [String] = []
            for id in ids {
                guard let count = state.kept[id] else { continue }
                if count > 1 {
                    state.kept[id] = count - 1
                } else {
                    state.kept[id] = nil
                    if state.keptAnswered.remove(id) != nil { freed.append(id) }
                }
            }
            return Self.mayClear(state) ? freed : []
        }
        if !clearing.isEmpty { _ = try? await copy.queue.forgetAnswered(ids: clearing) }
    }

    private static func isFinished(_ write: QueuedWrite) -> Bool {
        switch write.verdict {
        case .accepted?, .merged?, .conflicted?: true
        case nil, .refused?, .blocked?, .dead?: false
        }
    }

    // A write being made through `writeKeepingAnswer` has no name yet, and signing out reads which writes were sent.
    private static func mayClear(_ state: State) -> Bool {
        state.naming == 0 && !state.signingOut && !state.closing && !state.closed
    }

    // MARK: Updates

    private func hear(_ update: CopyUpdate) async {
        state.withLock { state in
            let before = state.connection
            state.connection = update.connection
            if case .keyRefused = update.connection {
                state.hydrating.held = true
            } else if case .keyRefused = before {
                state.hydrating.held = false
                state.hydrating.attempts = 0
                state.hydrating.notBefore = nil
            }
        }
        if case .needsHydration = update.connection { hydrateIfNeeded() }
        let touchesQueue =
            switch update.reread {
            case .everything: true
            case .parts(let parts): parts.queue
            }
        if touchesQueue { await readCounts() }
    }

    // MARK: Hydrating

    private func hydrateIfNeeded(retryingNow: Bool = false) {
        enum Next {
            case nothing
            case run
            case wait(until: Duration)
        }
        let next = state.withLock { state -> Next in
            guard !state.closed, !state.hydrating.running, !state.hydrating.held else { return .nothing }
            if !retryingNow {
                guard case .needsHydration = state.connection else { return .nothing }
            }
            if let notBefore = state.hydrating.notBefore, clock.now < notBefore {
                if state.hydrating.retry != nil, state.hydrating.retryAt == notBefore { return .nothing }
                return .wait(until: notBefore)
            }
            state.hydrating.running = true
            return .run
        }
        switch next {
        case .nothing: break
        case .wait(let until): scheduleHydrationRetry(until: until)
        case .run: Task { await self.hydrate() }
        }
    }

    private func scheduleHydrationRetry(until: Duration) {
        let retry = Task { [weak self, clock] in
            do { try await clock.sleep(for: until - clock.now) } catch { return }
            self?.hydrateIfNeeded()
        }
        state.withLock { state in
            state.hydrating.retry?.cancel()
            state.hydrating.retry = retry
            state.hydrating.retryAt = until
        }
    }

    private func hydrate() async {
        let outcome: Result<Void, any Error>
        do {
            _ = try await copy.hydrate(types: hydration.types, tier: hydration.tier, edgeTypes: hydration.edgeTypes)
            outcome = .success(())
        } catch {
            outcome = .failure(error)
        }
        state.withLock { state in
            state.hydrating.running = false
            switch outcome {
            case .success:
                state.hydrating.attempts = 0
                state.hydrating.notBefore = clock.now + pace.firstHydrationWait
            case .failure(let error):
                let refusal = error as? MarfaError
                if refusal?.isKeyRefusal == true {
                    state.hydrating.held = true
                    return
                }
                if case .closed? = refusal { return }
                state.hydrating.attempts += 1
                let backoff = min(
                    pace.firstHydrationWait * (1 << min(state.hydrating.attempts - 1, 30)), pace.mostHydrationWait)
                var wait = backoff
                if case .rateLimited(_, _, let seconds?, _)? = refusal { wait = max(wait, .seconds(seconds)) }
                state.hydrating.notBefore = clock.now + wait
            }
        }
        hydrateIfNeeded()
        // The core refuses a drain while the copy is not whole, so writes queued meanwhile wait for this one.
        if case .success = outcome { scheduleDrain(after: .zero) }
    }

    // MARK: Writing

    /// Gives the copy a new sign-in or key, as ``WorkingCopy/use(_:)`` does, and starts hydrating and draining again.
    public func use(_ server: Server) async throws {
        try await copy.use(server)
        state.withLock { state in
            state.hydrating.held = false
            state.hydrating.attempts = 0
            state.hydrating.notBefore = nil
        }
        hydrateIfNeeded()
        scheduleDrain(after: .zero)
    }

    /// Queues an edit to the item, as ``Items/update(_:_:)`` does, and drains soon after.
    ///
    /// Each edit is its own queued write; edits to one field are not merged into one.
    ///
    /// Throws what the copy throws, which is a refusal when `edit.baseVersion` is not the version the copy holds, and
    /// `closed` once the driver is closing, closed or signing out.
    public func update(_ id: String, _ edit: Edit) async throws -> QueuedWrite {
        try await write { try await $0.items.update(id, edit) }
    }

    /// Queues an edit read at an older version, as ``Items/updateAsRead(_:_:)`` does, and drains soon after.
    ///
    /// Throws as ``update(_:_:)`` does, except for a base version that has moved.
    public func updateAsRead(_ id: String, _ edit: Edit) async throws -> QueuedWrite {
        try await write { try await $0.items.updateAsRead(id, edit) }
    }

    /// Runs a write on the copy, updates the counts before it returns, and schedules a drain.
    ///
    /// The driver clears the write once it is accepted, merged or conflicted; to read its answer, make it with
    /// ``writeKeepingAnswer(_:)``. Throws `closed` once the driver is closing, closed or signing out.
    public func write<T: Sendable>(_ body: @Sendable (WorkingCopy) async throws -> T) async throws -> T {
        try admit()
        let result = try await body(copy)
        await wrote()
        return result
    }

    /// Reads the item.
    ///
    /// An item the copy does not hold yet, because the first hydration is still running, is fetched and pinned, so
    /// the read never throws `hydrationIncomplete`. The pin stays until ``WorkingCopy/unpin(_:)``. Meanwhile an item
    /// the server does not hold, or holds in the bin, throws `notFound` as ``WorkingCopy/pin(_:)`` does.
    public func item(_ id: String) async throws -> Item? {
        do {
            return try await copy.items.get(id)
        } catch MarfaError.hydrationIncomplete {
            _ = try await copy.pin(id)
            return try await copy.items.get(id)
        }
    }

    private func admit() throws {
        try state.withLock { try Self.refusal(of: $0) }
    }

    private static func refusal(of state: State) throws {
        if state.closing || state.closed { throw MarfaError.closed(message: "the driver is closed") }
        if state.signingOut && state.savingText == 0 { throw MarfaError.closed(message: "the driver is signing out") }
    }

    private func wrote() async {
        await readCounts()
        scheduleDrain(after: pace.drainDelay)
    }

    // MARK: Draining

    // Each call restarts the wait, so a burst of writes leads to one drain after the last of them.
    private func scheduleDrain(after wait: Duration) {
        state.withLock { state in
            guard !state.closed else { return }
            if state.draining.running {
                state.draining.again = true
                return
            }
            state.draining.timer?.cancel()
            state.draining.ticket += 1
            let ticket = state.draining.ticket
            state.draining.timer = Task { [weak self, clock] in
                if wait > .zero {
                    do { try await clock.sleep(for: wait) } catch { return }
                }
                await self?.pump(ticket)
            }
        }
    }

    private func pump(_ ticket: Int) async {
        let claimed = state.withLock { state -> Bool in
            guard state.draining.ticket == ticket else { return false }
            state.draining.timer = nil
            guard !state.closed, !state.draining.running else {
                state.draining.again = state.draining.again || state.draining.running
                return false
            }
            state.draining.running = true
            state.draining.again = false
            return true
        }
        guard claimed else { return }
        while true {
            if shouldDrain { _ = try? await copy.queue.drain() }
            let released = await releaseSpentKeys()
            let again = state.withLock { state -> Bool in
                let again = state.draining.again || released
                state.draining.again = false
                if !again { state.draining.running = false }
                return again
            }
            if !again { return }
        }
    }

    private var shouldDrain: Bool {
        state.withLock { state in
            if case .keyRefused = state.connection { return false }
            return !state.closed && !state.signingOut
        }
    }

    private func releaseSpentKeys() async -> Bool {
        guard let writes = await readCounts() else { return false }
        let spent = state.withLock { state in
            writes.filter { write in
                if case .blocked(.keySpent, _)? = write.verdict { return !state.released.contains(write.id) }
                return false
            }.map(\.id)
        }
        var released = false
        for id in spent {
            guard let done = try? await copy.queue.release(id, ifBlockedFor: .keySpent) else { continue }
            state.withLock { _ = $0.released.insert(id) }
            if done { released = true }
        }
        if released { await readCounts() }
        return released
    }

    /// Sends the queue once and answers the counts.
    @discardableResult
    public func sendNow() async -> SyncCounts {
        if shouldDrain { _ = try? await copy.queue.drain() }
        while await releaseSpentKeys() {
            if shouldDrain { _ = try? await copy.queue.drain() }
        }
        return counts
    }

    // MARK: Catching up

    /// Sends the queue, then asks the server for what changed, or hydrates when the copy needs it.
    ///
    /// Answers the time the copy last caught up, or `nil` when it could not, when it hydrates instead, when another
    /// call is already catching up, or when the server refused the key.
    @discardableResult
    public func catchUpNow() async -> Date? {
        let (connection, hydrationFailing) = state.withLock { state -> (CopyConnection?, Bool) in
            guard !state.closed, !state.catchingUp else { return (nil, false) }
            state.catchingUp = true
            return (state.connection, state.hydrating.attempts > 0)
        }
        guard let connection else { return nil }
        defer { state.withLock { $0.catchingUp = false } }
        await sendNow()
        switch connection {
        case .keyRefused, .closed: return nil
        case .needsHydration:
            state.withLock { $0.hydrating.notBefore = nil }
            hydrateIfNeeded()
            return nil
        case .offline where hydrationFailing:
            state.withLock { $0.hydrating.notBefore = nil }
            hydrateIfNeeded(retryingNow: true)
            return nil
        default:
            guard (try? await copy.catchUp()) != nil else { return nil }
            return try? await copy.status().lastSynced
        }
    }

    func hear(_ signal: PlatformSignal) async {
        switch signal {
        case .resigned: await sendNow()
        case .reachable: await catchUpNow()
        }
    }

    // MARK: Closing

    /// Stops the driver and closes the copy.
    ///
    /// The driver takes no new write from the moment this starts. Every write it took is already in the copy's queue.
    /// A call made while another is closing waits for it.
    public func close() async {
        let closing = state.withLock { state -> Task<Void, Never> in
            if let closing = state.closeTask { return closing }
            state.closing = true
            let closing = Task { await self.performClose() }
            state.closeTask = closing
            return closing
        }
        await closing.value
    }

    private func performClose() async {
        let (tasks, watchers, sinks) = state.withLock { state in
            state.closed = true
            let tasks = [state.following, state.hydrating.retry, state.draining.timer].compactMap { $0 }
            let sinks = Array(state.countSinks.values)
            state.countSinks = [:]
            return (tasks, state.watchers, sinks)
        }
        for task in tasks { task.cancel() }
        for watcher in watchers { watcher.stop() }
        for sink in sinks { sink.finish() }
        await copy.close()
    }

    func beginSigningOut() throws {
        try state.withLock { state in
            guard !state.closing, !state.closed, !state.signingOut else {
                throw MarfaError.closed(message: "the driver is closed or already signing out")
            }
            state.signingOut = true
        }
    }

    func endSigningOut() {
        state.withLock { $0.signingOut = false }
        // A drain that came due while signing out sent nothing, so text saved meanwhile would wait for the next write.
        scheduleDrain(after: .zero)
    }

    func savingText<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        state.withLock { $0.savingText += 1 }
        defer { state.withLock { $0.savingText -= 1 } }
        return try await body()
    }
}
