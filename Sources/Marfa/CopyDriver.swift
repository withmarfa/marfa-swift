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
/// within a short window on one version are queued as one write that carries every field any of them changed.
///
/// An edit waits in memory only until the window ends or until something else needs the queue to be in order, so
/// reading the item with `copy.items.get` or writing it through `copy` directly does not see it; call ``flush()``
/// first. A write through the driver to an item with a waiting edit queues that edit first and throws when it cannot.
///
/// The driver queues every waiting edit before each drain, when the app resigns active or enters the background, on
/// terminate, on ``signOut(store:using:removingStore:savingTextWith:deciding:)`` and on ``close()``.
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
        var closing = false
        var closed = false
        var closeTask: Task<Void, any Error>?
        var signingOut = false
        var savingText = 0
        var generation = 0
        var rejected: [RejectedEdit] = []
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

    /// Queues an edit to the item, joining any edit to it still waiting on the same version.
    ///
    /// An edit that retypes or re-keys the item, replaces its properties or is `exact` is queued at once, after the
    /// edit waiting for the item. So is a waiting edit read at another version, before this one is held.
    ///
    /// Edits are queued through ``Items/updateAsRead(_:_:)``, so a version that moved while one waited does not refuse
    /// it. Throws what the copy throws when the edit waiting for the item cannot be queued, and `closed` once the driver
    /// is closing, closed or signing out.
    public func update(_ id: String, _ edit: Edit) async throws -> EditReceipt {
        try await flushing.run { try await self.admitEdit(id, edit) }
    }

    private func admitEdit(_ id: String, _ edit: Edit) async throws -> EditReceipt {
        guard edit.isCoalescible else {
            try admit()
            try await flushLocked(id)
            let written = try await queue(id, edit)
            await wrote()
            return EditReceipt(outcome: .resolved(written))
        }
        while true {
            let step = try state.withLock {
                state -> (WriteOutcome?, (SyncCounts, [AsyncStream<SyncCounts>.Continuation])?) in
                try Self.refusal(of: state)
                if var held = state.buffer[id] {
                    guard held.baseVersion == edit.baseVersion else { return (nil, nil) }
                    let outcome = WriteOutcome()
                    held.add(edit, outcome: outcome)
                    state.buffer[id] = held
                    return (outcome, nil)
                }
                let outcome = WriteOutcome()
                state.generation += 1
                var held = BufferedEdits([.init(edit: edit, outcome: outcome)], generation: state.generation)
                held.timer = timer(for: id, generation: held.generation, after: pace.editWindow)
                state.buffer[id] = held
                return (outcome, publish(&state))
            }
            guard let outcome = step.0 else {
                try await flushLocked(id)
                continue
            }
            announce(step.1)
            scheduleDrain(after: pace.drainDelay)
            return EditReceipt(outcome: outcome)
        }
    }

    // The write is made apart from the caller's task, so a caller that is canceled cannot cancel the write of an edit
    // it did not make.
    private func queue(_ id: String, _ edit: Edit) async throws -> QueuedWrite {
        let items = copy.items
        return try await Task { try await items.updateAsRead(id, edit) }.value
    }

    /// Runs a write on the copy, then updates the counts and schedules a drain.
    ///
    /// The edits waiting for `item` are queued first, or every waiting edit when `item` is `nil`, so the queue holds
    /// writes in the order the app made them. The counts are updated before this returns.
    public func write<T: Sendable>(
        affecting item: String? = nil, _ body: @Sendable (WorkingCopy) async throws -> T
    ) async throws -> T {
        try admit()
        if let item { try await flush(item: item) } else { try await flush() }
        let result = try await body(copy)
        await wrote()
        return result
    }

    /// Reads the item as the person sees it, with every edit waiting for it queued.
    ///
    /// Throws when a waiting edit cannot be queued, since the read would not show it.
    ///
    /// An item the copy does not hold yet, because the first hydration is still running, is fetched and pinned, so
    /// the read never throws `hydrationIncomplete`. The pin stays until ``WorkingCopy/unpin(_:)``.
    public func item(_ id: String) async throws -> Item? {
        try await flush(item: id)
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

    // MARK: Flushing

    /// Queues every edit still waiting in memory.
    ///
    /// Throws the first error of an edit the copy could not take for now; that edit stays waiting and is tried again.
    public func flush() async throws {
        try await flushing.run { try await self.flushAll() }
    }

    /// Queues the edits still waiting for one item, as ``flush()`` does.
    public func flush(item id: String) async throws {
        try await flushing.run { try await self.flushLocked(id) }
    }

    private func flushAll() async throws {
        let ids = state.withLock { Array($0.buffer.keys) }
        var first: (any Error)?
        for id in ids {
            do { try await flushLocked(id) } catch { first = first ?? error }
        }
        if let first { throw first }
    }

    private func flushFromTimer(item id: String, generation: Int) async {
        await flushing.run {
            let fired = self.state.withLock { state -> Bool in
                guard state.buffer[id]?.generation == generation else { return false }
                state.buffer[id]?.timer = nil
                return true
            }
            if fired { try? await self.flushLocked(id) }
        }
    }

    private func timer(for id: String, generation: Int, after wait: Duration) -> Task<Void, Never> {
        Task { [weak self, clock] in
            do { try await clock.sleep(for: wait) } catch { return }
            await self?.flushFromTimer(item: id, generation: generation)
        }
    }

    // Runs under `flushing`. An edit the copy cannot take for now goes back to waiting, before anything made later.
    private func flushLocked(_ id: String) async throws {
        guard
            let taken = state.withLock({ state -> BufferedEdits? in
                guard let taken = state.buffer.removeValue(forKey: id) else { return nil }
                taken.timer?.cancel()
                return taken
            })
        else { return }
        do {
            let written = try await queue(id, taken.merged)
            for part in taken.parts { part.outcome.resolve(.success(written)) }
        } catch {
            if Self.isRetriable(error) {
                hold(id, taken.parts, failures: taken.failures + 1)
                throw error
            }
            if taken.parts.count > 1 {
                try await writeApart(id, taken)
            } else {
                refuse(id, taken.parts[0], error)
            }
        }
        await wrote()
    }

    private func writeApart(_ id: String, _ taken: BufferedEdits) async throws {
        for (index, part) in taken.parts.enumerated() {
            do {
                part.outcome.resolve(.success(try await queue(id, part.edit)))
            } catch {
                if Self.isRetriable(error) {
                    hold(id, Array(taken.parts[index...]), failures: taken.failures + 1)
                    throw error
                }
                refuse(id, part, error)
            }
        }
    }

    private static func isRetriable(_ error: any Error) -> Bool {
        guard let error = error as? MarfaError else { return true }
        return error.isTransient
    }

    private func hold(_ id: String, _ parts: [BufferedEdits.Part], failures: Int) {
        let published = state.withLock { state -> (SyncCounts, [AsyncStream<SyncCounts>.Continuation])? in
            state.generation += 1
            var held = BufferedEdits(parts, generation: state.generation, failures: failures)
            let wait = min(pace.editWindow * (1 << min(failures, 10)), .seconds(30))
            held.timer = timer(for: id, generation: held.generation, after: wait)
            state.buffer[id] = held
            return publish(&state)
        }
        announce(published)
    }

    private func refuse(_ id: String, _ part: BufferedEdits.Part, _ error: any Error) {
        part.outcome.resolve(.failure(error))
        guard let error = error as? MarfaError else { return }
        let rejected = RejectedEdit(itemId: id, edit: part.edit, error: error)
        let sinks = state.withLock { state -> [AsyncStream<RejectedEdit>.Continuation] in
            state.rejected.append(rejected)
            return Array(state.rejectedSinks.values)
        }
        for sink in sinks { sink.yield(rejected) }
    }

    /// The edits the copy refused that no one has taken yet, each whole, oldest first.
    ///
    /// ``rejectedEdits()`` tells an app only while it listens; this keeps every refusal until it is taken.
    public func takeRejectedEdits() -> [RejectedEdit] {
        state.withLock { state in
            defer { state.rejected = [] }
            return state.rejected
        }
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
            try? await flush()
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
            state.withLock { _ = $0.released.insert(id) }
            if (try? await copy.queue.release(id, ifBlockedFor: .keySpent)) == true { released = true }
        }
        if released { await readCounts() }
        return released
    }

    /// Queues every waiting edit it can, sends the queue once and answers the counts.
    @discardableResult
    public func sendNow() async -> SyncCounts {
        try? await flush()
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
        case .terminating: try? await flush()
        case .reachable: await catchUpNow()
        }
    }

    // MARK: Closing

    /// Queues every waiting edit, stops the driver and closes the copy.
    ///
    /// The driver takes no new write from the moment this starts. The copy closes even when the copy could not take an
    /// edit for now; that throws ``CloseError/editsNotQueued(_:)`` with each such edit whole. An edit the copy refuses
    /// goes to ``takeRejectedEdits()``, as at any flush, and does not make this throw.
    ///
    /// A call made while another is closing waits for it and gets its result.
    public func close() async throws {
        let closing = state.withLock { state -> Task<Void, any Error> in
            if let closing = state.closeTask { return closing }
            state.closing = true
            let closing = Task { try await self.performClose() }
            state.closeTask = closing
            return closing
        }
        try await closing.value
    }

    private func performClose() async throws {
        let unqueued = await flushing.run { await self.queueEverythingOrGiveUp() }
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
        if !unqueued.isEmpty { throw CloseError.editsNotQueued(unqueued) }
    }

    private func queueEverythingOrGiveUp() async -> [RejectedEdit] {
        var failure: (any Error)?
        while failure == nil, state.withLock({ !$0.buffer.isEmpty }) {
            do { try await flushAll() } catch { failure = error }
        }
        let left = state.withLock { state -> [String: BufferedEdits] in
            defer { state.buffer = [:] }
            for held in state.buffer.values { held.timer?.cancel() }
            return state.buffer
        }
        let closed = MarfaError.closed(message: "the driver closed before the edit was queued")
        let reason = failure as? MarfaError ?? closed
        var edits: [RejectedEdit] = []
        for (id, held) in left {
            for part in held.parts {
                part.outcome.resolve(.failure(reason))
                edits.append(RejectedEdit(itemId: id, edit: part.edit, error: reason))
            }
        }
        return edits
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
    }

    func savingText<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        state.withLock { $0.savingText += 1 }
        defer { state.withLock { $0.savingText -= 1 } }
        return try await body()
    }
}
