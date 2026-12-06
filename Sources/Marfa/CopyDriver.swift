import Foundation
import Synchronization

/// How many writes an app has not got to its server, as ``CopyDriver/counts`` tells it.
public struct SyncCounts: Sendable, Hashable {
    /// Writes with no answer yet, `waiting` ones included, and one for each item holding edits the driver has not
    /// queued yet.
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
/// than a rate limit asks, and stops after a refused key until ``use(_:)`` gives the copy a new one. It drains the queue
/// soon after each write made through it, releases a write blocked on a spent key once, and catches up at once when the
/// network path becomes satisfied and when the Mac wakes or the app returns to the foreground.
///
/// Write through ``update(_:_:)`` and ``write(affecting:_:)``, and read through ``item(_:)``. Edits to one item made
/// within a short window are queued as one write that carries every field any of them changed.
///
/// Edits wait in memory until the window ends, so reading the item with `copy.items.get` or writing it through `copy` directly does not
/// see them; call ``flush()`` first. The driver queues every waiting edit before each drain, when the app resigns
/// active or enters the background, on terminate, on ``signOut(store:using:removingStore:deciding:)`` and on
/// ``close()``.
///
/// The driver holds one ``WorkingCopy/updates()`` sequence for as long as it lives, so the copy follows its server.
public final class CopyDriver: Sendable {
    /// The copy the driver keeps in step.
    public let copy: WorkingCopy

    struct Pace: Sendable {
        var editWindow: Duration
        var drainDelay: Duration
        var firstHydrationWait: Duration
        var mostHydrationWait: Duration

        static let standard = Pace(
            editWindow: .milliseconds(300), drainDelay: .milliseconds(600), firstHydrationWait: .seconds(5),
            mostHydrationWait: .seconds(300))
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
        var running = false
        var again = false
    }

    private struct State {
        var queued = SyncCounts.none
        var counts = SyncCounts.none
        var countsRead = 0
        var countsShown = 0
        var countSinks: [UUID: AsyncStream<SyncCounts>.Continuation] = [:]
        var rejectedSinks: [UUID: AsyncStream<RejectedEdit>.Continuation] = [:]
        var buffer: [String: BufferedEdits] = [:]
        var connection = CopyConnection.connecting
        var hydrating = Hydrating()
        var draining = Draining()
        var released: Set<String> = []
        var closed = false
        var signingOut = false
        var catchingUp = false
        var following: Task<Void, Never>?
        var watchers: [PlatformWatch] = []
    }

    let hydration: CopyHydration
    let pace: Pace
    private let clock: Feed.RefillClock
    private let state = Mutex(State())
    private let flushing = AsyncLock()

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
            for task in state.buffer.values.compactMap(\.timer) { task.cancel() }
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

    /// The edits the copy refused when the driver queued them, each whole.
    public func rejectedEdits() -> AsyncStream<RejectedEdit> {
        let (stream, continuation) = AsyncStream<RejectedEdit>.makeStream()
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { $0.rejectedSinks[id] = nil }
        }
        state.withLock { $0.rejectedSinks[id] = continuation }
        return stream
    }

    private func publish(_ state: inout State) -> (SyncCounts, [AsyncStream<SyncCounts>.Continuation])? {
        var counts = state.queued
        counts.unsent += state.buffer.count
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
            state.queued = queued
            return publish(&state)
        }
        announce(published)
        return writes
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

    private func hydrateIfNeeded() {
        enum Next {
            case nothing
            case run
            case wait(until: Duration)
        }
        let next = state.withLock { state -> Next in
            guard !state.closed, !state.hydrating.running, !state.hydrating.held,
                case .needsHydration = state.connection
            else { return .nothing }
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
                guard let error = error as? MarfaError else { return }
                if error.isKeyRefusal {
                    state.hydrating.held = true
                    return
                }
                if case .closed = error { return }
                state.hydrating.attempts += 1
                let backoff = min(
                    pace.firstHydrationWait * (1 << min(state.hydrating.attempts - 1, 30)), pace.mostHydrationWait)
                var wait = backoff
                if case .rateLimited(_, _, let seconds?, _) = error { wait = max(wait, .seconds(seconds)) }
                state.hydrating.notBefore = clock.now + wait
            }
        }
        hydrateIfNeeded()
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

    /// Queues an edit to the item, joining any edit to it still waiting.
    ///
    /// An edit that retypes or re-keys the item, replaces its properties or is `exact` is queued at once, after the
    /// edits waiting for the item. Throws `closed` once the driver is closed or signing out.
    public func update(_ id: String, _ edit: Edit) async throws -> EditReceipt {
        try admit()
        guard edit.isCoalescible else {
            await flush(item: id)
            let written = try await copy.items.update(id, edit)
            await wrote()
            return EditReceipt(outcome: .resolved(written))
        }
        let (outcome, published) = state.withLock {
            state -> (WriteOutcome, (SyncCounts, [AsyncStream<SyncCounts>.Continuation])?) in
            if var held = state.buffer[id] {
                held.add(edit)
                state.buffer[id] = held
                return (held.outcomes[0], nil)
            }
            let outcome = WriteOutcome()
            var held = BufferedEdits(edit, outcome: outcome)
            held.timer = timer(for: id, after: pace.editWindow)
            state.buffer[id] = held
            return (outcome, publish(&state))
        }
        announce(published)
        scheduleDrain(after: pace.drainDelay)
        return EditReceipt(outcome: outcome)
    }

    /// Runs a write on the copy, then updates the counts and schedules a drain.
    ///
    /// The edits waiting for `item` are queued first, or every waiting edit when `item` is `nil`, so the queue holds
    /// writes in the order the app made them. The counts are updated before this returns.
    public func write<T: Sendable>(
        affecting item: String? = nil, _ body: @Sendable (WorkingCopy) async throws -> T
    ) async throws -> T {
        try admit()
        if let item { await flush(item: item) } else { await flush() }
        let result = try await body(copy)
        await wrote()
        return result
    }

    /// Reads the item as the person sees it, with every edit waiting for it queued.
    ///
    /// An item the copy does not hold yet, because the first hydration is still running, is fetched and pinned, so
    /// the read never throws `hydrationIncomplete`. The pin stays until ``WorkingCopy/unpin(_:)``.
    public func item(_ id: String) async throws -> Item? {
        await flush(item: id)
        do {
            return try await copy.items.get(id)
        } catch MarfaError.hydrationIncomplete {
            _ = try await copy.pin(id)
            return try await copy.items.get(id)
        }
    }

    private func admit() throws {
        let refusal = state.withLock { state -> String? in
            if state.closed { return "the driver is closed" }
            if state.signingOut { return "the driver is signing out" }
            return nil
        }
        if let refusal { throw MarfaError.closed(message: refusal) }
    }

    private func wrote() async {
        await readCounts()
        scheduleDrain(after: pace.drainDelay)
    }

    // MARK: Flushing

    /// Queues every edit still waiting in memory.
    public func flush() async {
        await flushing.run {
            let ids = self.state.withLock { Array($0.buffer.keys) }
            for id in ids { await self.flushLocked(id) }
        }
    }

    /// Queues the edits still waiting for one item.
    public func flush(item id: String) async {
        await flushing.run { await self.flushLocked(id) }
    }

    private func flushFromTimer(item id: String) async {
        await flushing.run { await self.flushLocked(id, ownTimer: true) }
    }

    private func timer(for id: String, after wait: Duration) -> Task<Void, Never> {
        Task { [weak self, clock] in
            do { try await clock.sleep(for: wait) } catch { return }
            await self?.flushFromTimer(item: id)
        }
    }

    // The timer that calls this must not cancel itself: the cancellation would reach the write it is making.
    private func flushLocked(_ id: String, ownTimer: Bool = false) async {
        guard
            let taken = state.withLock({ state -> BufferedEdits? in
                guard let taken = state.buffer.removeValue(forKey: id) else { return nil }
                if !ownTimer { taken.timer?.cancel() }
                return taken
            })
        else { return }
        var written: QueuedWrite?
        var failure: (any Error)?
        var retry: BufferedEdits?
        do {
            written = try await copy.items.update(id, taken.merged)
        } catch let error as MarfaError where error.isTransient {
            retry = taken
            failure = error
        } catch {
            failure = error
            if taken.parts.count > 1 {
                (written, failure) = await writeApart(id, taken.parts)
            } else {
                reject(id, taken.merged, error)
            }
        }
        if var retry {
            retry.failures += 1
            let wait = min(pace.editWindow * (1 << min(retry.failures, 10)), .seconds(30))
            retry.timer = timer(for: id, after: wait)
            let published = state.withLock { state -> (SyncCounts, [AsyncStream<SyncCounts>.Continuation])? in
                if let newer = state.buffer[id] {
                    newer.timer?.cancel()
                    retry.absorb(newer)
                }
                state.buffer[id] = retry
                return publish(&state)
            }
            announce(published)
            return
        }
        let result: Result<QueuedWrite, any Error> =
            written.map { .success($0) } ?? .failure(failure ?? MarfaError.closed(message: "the edit was not queued"))
        for outcome in taken.outcomes { outcome.resolve(result) }
        await wrote()
    }

    private func writeApart(_ id: String, _ parts: [Edit]) async -> (QueuedWrite?, (any Error)?) {
        var last: QueuedWrite?
        var firstFailure: (any Error)?
        for part in parts {
            do {
                last = try await copy.items.update(id, part)
            } catch {
                firstFailure = firstFailure ?? error
                reject(id, part, error)
            }
        }
        return (last, last == nil ? firstFailure : nil)
    }

    private func reject(_ id: String, _ edit: Edit, _ error: any Error) {
        guard let error = error as? MarfaError else { return }
        let sinks = state.withLock { Array($0.rejectedSinks.values) }
        for sink in sinks { sink.yield(RejectedEdit(itemId: id, edit: edit, error: error)) }
    }

    // MARK: Draining

    private func scheduleDrain(after wait: Duration) {
        state.withLock { state in
            guard !state.closed else { return }
            if state.draining.running {
                state.draining.again = true
                return
            }
            guard state.draining.timer == nil else { return }
            state.draining.timer = Task { [weak self, clock] in
                if wait > .zero {
                    do { try await clock.sleep(for: wait) } catch { return }
                }
                await self?.pump()
            }
        }
    }

    private func pump() async {
        let claimed = state.withLock { state -> Bool in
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
            await flush()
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
            return !state.closed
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
            state.withLock { _ = $0.released.insert(id) }
            if (try? await copy.queue.release(id, ifBlockedFor: .keySpent)) == true { released = true }
        }
        if released { await readCounts() }
        return released
    }

    /// Queues every waiting edit, sends the queue once and answers the counts.
    @discardableResult
    public func sendNow() async -> SyncCounts {
        await flush()
        if shouldDrain { _ = try? await copy.queue.drain() }
        while await releaseSpentKeys() {
            if shouldDrain { _ = try? await copy.queue.drain() }
        }
        return counts
    }

    // MARK: Catching up

    /// Sends the queue, then asks the server for what changed, or hydrates when the copy needs it.
    ///
    /// Answers the time the copy last caught up, or `nil` when it could not, or when the server refused the key.
    @discardableResult
    public func catchUpNow() async -> Date? {
        let connection = state.withLock { state -> CopyConnection? in
            guard !state.closed, !state.catchingUp else { return nil }
            state.catchingUp = true
            return state.connection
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
        default:
            guard (try? await copy.catchUp()) != nil else { return nil }
            return try? await copy.status().lastSynced
        }
    }

    func hear(_ signal: PlatformSignal) async {
        switch signal {
        case .resigned: await sendNow()
        case .terminating: await flush()
        case .reachable: await catchUpNow()
        }
    }

    // MARK: Closing

    /// Queues every waiting edit, stops the driver and closes the copy.
    public func close() async {
        await flush()
        let (tasks, watchers, sinks) = state.withLock { state in
            state.closed = true
            let tasks = [state.following, state.hydrating.retry, state.draining.timer].compactMap { $0 }
            let sinks = Array(state.countSinks.values)
            state.countSinks = [:]
            let rejected = Array(state.rejectedSinks.values)
            state.rejectedSinks = [:]
            return (tasks, state.watchers, (sinks, rejected))
        }
        for task in tasks { task.cancel() }
        for watcher in watchers { watcher.stop() }
        for sink in sinks.0 { sink.finish() }
        for sink in sinks.1 { sink.finish() }
        await copy.close()
    }

    func beginSigningOut() throws {
        try state.withLock { state in
            guard !state.closed, !state.signingOut else {
                throw MarfaError.closed(message: "the driver is closed or already signing out")
            }
            state.signingOut = true
        }
    }

    func endSigningOut() {
        state.withLock { $0.signingOut = false }
    }
}
