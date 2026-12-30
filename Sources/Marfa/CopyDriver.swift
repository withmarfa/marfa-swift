import Foundation
import Synchronization

/// How many writes an app has not got to its server, as ``CopyDriver/counts`` tells it.
///
/// Each write the server has not taken is in exactly one of `unsent` and `stuck`, by its ``WriteStanding``.
public struct SyncCounts: Sendable, Hashable {
    /// Writes the driver sends without the app or the person acting on a write.
    ///
    /// They are writes with no answer yet that nothing holds back, writes blocked on a spent key the driver has not
    /// released yet and the app has not named through ``CopyDriver/neverRelease(_:)``, writes waiting for a sign-in
    /// the server accepts, and writes held behind any of these.
    public var unsent: Int
    /// Writes held behind another write, also counted in `unsent` when that write will be sent and in `stuck` when it
    /// will not.
    ///
    /// It is not a third share: `unsent + stuck` is every write the server has not taken, and `unsent - waiting` is not
    /// the writes going now.
    public var waiting: Int
    /// Writes not sent until the app or the person acts on them, or on the write they wait behind: refused, dead and
    /// blocked writes (a write that needs a permission its sign-in lacks, a create naming a source its key does not
    /// claim, and one blocked on a spent key the driver already released once or the app named never to release,
    /// included), and the writes held behind those.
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
/// It drains the queue a short while after the last write made through it, and at once when a hydration it runs
/// succeeds or the copy starts following with a write to send. It releases a write blocked on a spent key once after a
/// drain that ran, unless the app names it through ``neverRelease(_:)``.
///
/// It catches up at once when the Mac wakes and, on iOS, when the app returns to the foreground, and a second after the
/// network comes back or its interfaces or gateway change, as when a VPN connects.
///
/// Write through ``update(_:_:)``, ``updateAsRead(_:_:)`` and ``write(_:)``, and read through ``item(_:)``. Each call
/// queues its write on the copy at once, as the copy's own call does, so the queue holds every write the app has made
/// and a driver that is released loses none.
///
/// Each time it reads the queue, it clears the writes the server accepted, merged or conflicted, except those named
/// through ``writeKeepingAnswer(_:)`` or ``keepAnswers(for:)``, unless it was made with
/// ``AnsweredWrites/clearedByApp``. Refused, blocked and dead writes stay. It clears nothing while signing out.
///
/// The driver holds one ``WorkingCopy/updates()`` sequence for as long as it lives, except while ``hold()`` holds it,
/// so the copy follows its server.
public final class CopyDriver: Sendable {
    /// Who clears the writes the server accepted, merged or conflicted from the queue.
    ///
    /// The driver clears an answer whichever drain got it, including a drain the copy ran by itself, whose report
    /// `afterDrain` does not get.
    public enum AnsweredWrites: Sendable, Hashable {
        /// The driver clears each one whenever it reads the queue, unless the app keeps it by name.
        case clearedByDriver
        /// The driver never clears one, so an app that reads answers across launches finds them; the app clears them
        /// with ``Queue/forgetAnswered(ids:)``.
        case clearedByApp
    }

    /// The copy the driver keeps in step.
    public let copy: WorkingCopy

    struct Pace: Sendable {
        var drainDelay: Duration
        var firstHydrationWait: Duration
        var mostHydrationWait: Duration
        var routeSettle: Duration

        static let standard = Pace(
            drainDelay: .milliseconds(600), firstHydrationWait: .seconds(5), mostHydrationWait: .seconds(300),
            routeSettle: .seconds(1))
    }

    private struct Hydrating {
        var running = false
        // The running fill, when the driver started it: no caller can cancel it, so whatever must not wait for it does.
        var own: Task<Void, Never>?
        // The running fill is a download, and nothing drains: the core would refuse the drain, and the copy would then
        // show that it needs a hydration.
        var downloading = false
        // Counts the downloads begun, so a call shares how one that ran beside it ended.
        var downloads = 0
        var downloaded: (download: Int, outcome: Result<Void, any Error>)?
        // The copy's key epoch as the server refused a fill of the driver's own.
        var refusedKey: Int?
        var attempts = 0
        var notBefore: Duration?
        var retry: Task<Void, Never>?
        var retryAt: Duration?

        mutating func startAgain() {
            refusedKey = nil
            attempts = 0
            notBefore = nil
        }
    }

    private struct Draining {
        var timer: Task<Void, Never>?
        var ticket = 0
        var running = false
        var again = false
        var writes = 0
        var recount = false
        var rounds = 0
        var settling: Int?
    }

    private struct State {
        var hydration: CopyHydration
        var counts = SyncCounts.none
        var standings: [String: WriteStanding] = [:]
        var countsRead = 0
        var countsShown = 0
        var countSinks: [UUID: AsyncStream<SyncCounts>.Continuation] = [:]
        var connection = CopyConnection.connecting
        var connectionRefused: Bool {
            if case .keyRefused = connection { true } else { false }
        }
        var hydrating = Hydrating()
        // Nothing is sent or filled until the app gives the copy another key: its connection says so, or a fill of the
        // driver's own was refused while the copy reads as needing one.
        var keyRefused: Bool { connectionRefused || hydrating.refusedKey != nil }
        var draining = Draining()
        // Claimed in the same step that checks `neverReleased`, before the release is asked of the copy.
        var released: Set<String> = []
        // The key each write was released from: a read still showing it is from before the release landed.
        var releasedFrom: [String: String] = [:]
        var neverReleased: Set<String>
        var closing = false
        var closed = false
        var closeTask: Task<Void, Never>?
        var signingOut = false
        var savingText = 0
        var kept: [String: Int] = [:]
        var keptAnswered: Set<String> = []
        var naming = 0
        var catchingUp = false
        // A signal that came during a catch-up, which may be waiting on a connection the signal says is gone.
        var catchUpAgain = false
        var routes = RouteChanges()
        var routeSettling: Task<Void, Never>?
        var holds = 0
        var following: Task<Void, Never>?
        var watchers: [PlatformWatch] = []
        // Callers waiting for a drain or a hydration to end; each checks its own condition again when woken.
        var idleWaiters: [CheckedContinuation<Bool, Never>] = []

        var releases: Releases { Releases(done: released.union(neverReleased), from: releasedFrom) }
    }

    private struct Releases {
        var done: Set<String>
        var from: [String: String]
    }

    /// Who clears answered writes, as the app chose when it made the driver.
    public let answeredWrites: AnsweredWrites
    let afterDrain: (@Sendable (DrainReport) async -> Void)?
    let pace: Pace
    private let clock: Feed.RefillClock
    private let state: Mutex<State>

    private struct DrainRound: Sendable {
        let driver: ObjectIdentifier
        let round: Int
    }

    // Names the round whose `afterDrain` a task runs in. A task the hook starts inherits it, so it counts only while
    // `draining.settling` still names that round: a call from it that would wait for the drain running it does not.
    @TaskLocal private static var settling: DrainRound?

    private var insideDrain: Bool {
        guard let mark = Self.settling, mark.driver == ObjectIdentifier(self) else { return false }
        return state.withLock { $0.draining.settling == mark.round }
    }

    /// Starts keeping `copy` in step, hydrating it as `hydration` says.
    ///
    /// `afterDrain` gets the report of every drain the driver finishes, before the driver releases writes on a spent
    /// key and reads the counts, so what it changes in the queue shows in the same counts. It may write through the
    /// driver, which drains again, but must not wait for a drain: ``sendNow()`` from it only asks for another drain,
    /// and ``close()`` from it returns before the copy is closed.
    ///
    /// It gets no report of a drain that ends in an error, though the server may have answered some writes first, or of
    /// one the copy runs by itself, such as when its server comes back. ``WorkingCopy/changes()`` tells the answers of
    /// any drain that finishes. To find every answer in the queue, use ``writeKeepingAnswer(_:)`` or
    /// ``AnsweredWrites/clearedByApp``.
    ///
    /// Once the driver is closing or signing out, only a write made through the driver since the last drain began, or a
    /// released write on a spent key, runs another drain.
    ///
    /// `neverReleasing` names writes the driver never releases, as ``neverRelease(_:)`` does, from before its first
    /// drain.
    public convenience init(
        copy: WorkingCopy, hydrating hydration: CopyHydration, answeredWrites: AnsweredWrites = .clearedByDriver,
        neverReleasing: Set<String> = [], afterDrain: (@Sendable (DrainReport) async -> Void)? = nil
    ) {
        self.init(
            copy: copy, hydrating: hydration, answeredWrites: answeredWrites, neverReleasing: neverReleasing,
            afterDrain: afterDrain, pace: .standard, clock: .continuous, platform: .live)
    }

    init(
        copy: WorkingCopy, hydrating hydration: CopyHydration, answeredWrites: AnsweredWrites = .clearedByDriver,
        neverReleasing: Set<String> = [], afterDrain: (@Sendable (DrainReport) async -> Void)? = nil, pace: Pace,
        clock: Feed.RefillClock, platform: PlatformSignals
    ) {
        self.copy = copy
        self.answeredWrites = answeredWrites
        self.afterDrain = afterDrain
        self.pace = pace
        self.clock = clock
        state = Mutex(State(hydration: hydration, neverReleased: neverReleasing))
        copy.lifecycle.onKeyChange { [weak self] in self?.state.withLock { $0.hydrating.own }?.cancel() }
        follow()
        let watchers = platform.start(self)
        state.withLock { $0.watchers = watchers }
    }

    private func follow() {
        let updates = copy.updates()
        let following = Task { [weak self] in
            for await update in updates {
                guard let self else { return }
                await self.hear(update)
            }
        }
        let unwanted = state.withLock { state -> Task<Void, Never>? in
            guard !state.closed, state.holds == 0 else { return following }
            state.following = following
            return nil
        }
        unwanted?.cancel()
    }

    private func waitUntil(_ ready: (inout State) -> Bool) async {
        while true {
            let done = await withCheckedContinuation { (waiting: CheckedContinuation<Bool, Never>) in
                let now = state.withLock { state -> Bool in
                    if ready(&state) { return true }
                    state.idleWaiters.append(waiting)
                    return false
                }
                if now { waiting.resume(returning: true) }
            }
            if done { return }
        }
    }

    private static func wake(_ waiters: [CheckedContinuation<Bool, Never>]) {
        for waiter in waiters { waiter.resume(returning: false) }
    }

    deinit {
        state.withLock { state in
            state.following?.cancel()
            state.hydrating.retry?.cancel()
            state.draining.timer?.cancel()
            state.routeSettling?.cancel()
            for watcher in state.watchers { watcher.stop() }
        }
    }

    // MARK: Counts

    /// The counts as they stand, updated before a call made through the driver returns.
    public var counts: SyncCounts { state.withLock { $0.counts } }

    /// Where each write the server has not taken stands, as of the queue read that produced ``counts``.
    ///
    /// The same read gives both, classified with the writes the driver had released once or was named never to release,
    /// and the connection it had when the read came back. Once the server has refused the copy's key, a write the driver
    /// would send reads ``WriteStanding/waitsForSignIn``, since it sends nothing until the copy follows its server again.
    /// After the driver is closed it holds the last one it read.
    public var standings: [String: WriteStanding] { state.withLock { $0.standings } }

    /// Where each unsent write in `writes` stands, keyed by its ID, for a queue the app read itself.
    ///
    /// Pass every write of ``Queue/all()``, or of a ``SignOutQuestion``: a write held behind one that is not in `writes`
    /// is not held, and an answered write has no entry.
    ///
    /// A write the driver released that still shows the key it was released from is read from before the release, so it
    /// stands ``WriteStanding/willRelease``.
    public func standings(of writes: [QueuedWrite]) -> [String: WriteStanding] {
        let (releases, keyRefused) = state.withLock { ($0.releases, $0.keyRefused) }
        return WriteStanding.of(writes, released: releases.done, releasedFrom: releases.from, keyRefused: keyRefused)
    }

    // The writes the driver will not release again, those named never to release included.
    func releasedOnce() -> Set<String> { state.withLock { $0.releases.done } }

    /// Never releases these writes when they are blocked on a spent key, so each stands
    /// ``WriteStanding/blocked(_:)`` until the app releases or withdraws it.
    ///
    /// A release the driver began before the call still happens. The driver keeps which writes it released only while
    /// it runs, so pass the writes the app has given up on as `neverReleasing` when making the next driver.
    public func neverRelease(_ ids: some Sequence<String>) {
        let named = state.withLock { state -> Bool in
            let before = state.neverReleased.count
            state.neverReleased.formUnion(ids)
            return state.neverReleased.count > before && !state.closed
        }
        // A read that runs while a drain does is held back for that drain's own read, so the older snapshot never
        // lands over this one.
        if named { Task { await self.readCounts(duringDrain: false) } }
    }

    /// The counts now and again each time they or ``standings`` change, so the totals can repeat.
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

    private func publish(_ counts: SyncCounts, _ standings: [String: WriteStanding], in state: inout State) -> (
        SyncCounts, [AsyncStream<SyncCounts>.Continuation]
    )? {
        guard counts != state.counts || standings != state.standings else { return nil }
        state.counts = counts
        state.standings = standings
        return (counts, Array(state.countSinks.values))
    }

    private func announce(_ published: (SyncCounts, [AsyncStream<SyncCounts>.Continuation])?) {
        guard let (counts, sinks) = published else { return }
        for sink in sinks { sink.yield(counts) }
    }

    // A read the follow asks for while a drain runs publishes nothing, so `afterDrain` settles before the counts show
    // the drain's answers.
    @discardableResult
    private func readCounts(duringDrain: Bool = true) async -> [QueuedWrite]? {
        let ticket = state.withLock { state -> Int in
            state.countsRead += 1
            return state.countsRead
        }
        guard let writes = try? await copy.queue.all() else { return nil }
        let (deferred, releases, keyRefused) = state.withLock { state -> (Bool, Releases, Bool) in
            guard !duringDrain, state.draining.running else { return (false, state.releases, state.keyRefused) }
            state.draining.recount = true
            return (true, Releases(done: [], from: [:]), false)
        }
        // The read after the drain publishes and clears together, so no answer leaves before the counts show it.
        if deferred { return writes }
        let standings = WriteStanding.of(
            writes, released: releases.done, releasedFrom: releases.from, keyRefused: keyRefused)
        let counts = SyncCounts(counting: writes, by: standings)
        let published = state.withLock { state -> (SyncCounts, [AsyncStream<SyncCounts>.Continuation])? in
            guard ticket > state.countsShown else { return nil }
            state.countsShown = ticket
            return publish(counts, standings, in: &state)
        }
        announce(published)
        guard answeredWrites == .clearedByDriver else { return writes }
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
    /// The write is named before the driver can clear it, however soon a drain answers it. With
    /// ``AnsweredWrites/clearedByApp`` the driver clears no answer, and this runs the write as ``write(_:)`` does.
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
    /// ``writeKeepingAnswer(_:)``. Each call is undone by one call to ``stopKeepingAnswers(for:)``. Has no effect with
    /// ``AnsweredWrites/clearedByApp``.
    public func keepAnswers(for ids: some Sequence<String>) {
        state.withLock { state in
            for id in ids { state.kept[id, default: 0] += 1 }
        }
    }

    /// Undoes one ``keepAnswers(for:)`` or ``writeKeepingAnswer(_:)`` for each write, and clears the answered ones no
    /// call still keeps.
    ///
    /// Has no effect with ``AnsweredWrites/clearedByApp``: the app clears answers itself.
    public func stopKeepingAnswers(for ids: some Sequence<String>) async {
        guard answeredWrites == .clearedByDriver else { return }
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

    #if DEBUG
    var heard: CopyConnection { state.withLock { $0.connection } }
    #endif

    private func hear(_ update: CopyUpdate) async {
        let (refusalMoved, arrived) = state.withLock { state -> (Bool, Bool) in
            let before = (state.keyRefused, state.connectionRefused)
            let wasFollowing = state.connection == .following
            state.connection = update.connection
            // The app can give the copy another key while the driver is held and hears nothing of it.
            let key = copy.lifecycle.keyEpoch
            let replaced = state.hydrating.refusedKey.map { key >= 0 && $0 != key } ?? false
            if !state.connectionRefused, before.1 || replaced { state.hydrating.startAgain() }
            let refusalMoved = state.keyRefused != before.0
            return (refusalMoved, state.connection == .following && (!wasFollowing || refusalMoved))
        }
        if case .needsHydration = update.connection { hydrateIfNeeded() }
        let touchesQueue =
            switch update.reread {
            case .everything: true
            case .parts(let parts): parts.queue
            }
        guard touchesQueue || refusalMoved || arrived else { return }
        let writes = await readCounts(duringDrain: false)
        // The core drains by itself only after its server was lost or a drain left a write undelivered. Judged on the
        // writes just read: `standings` is older while a drain runs, one that found the key refused included.
        guard arrived, let writes else { return }
        if standings(of: writes).values.contains(where: \.willBeSent) { scheduleDrain(after: .zero) }
    }

    // MARK: Hydrating

    /// What the driver fills the copy with when it needs a hydration.
    public var hydration: CopyHydration { state.withLock { $0.hydration } }

    /// Fills the copy for `hydration` now, keeping every queued write.
    ///
    /// It fills as ``WorkingCopy/hydrate(types:tier:edgeTypes:inPlaceOnly:)`` does, after waiting for a fill the driver
    /// is running already. Once this one succeeds, the driver fills with `hydration` from then on and drains at once.
    /// When it fails, the driver keeps its hydration, retries with it as usual if the copy needs a fill, and stops
    /// filling after a refused key, as for its own fills.
    ///
    /// Throws what the fill throws, and `closed` while the driver is held, closing or closed.
    public func hydrate(_ hydration: CopyHydration) async throws {
        try await hydrate(adopting: hydration)
    }

    private func hydrate(adopting adopted: CopyHydration?, evenHeld: Bool = false) async throws {
        try await waitToFill(evenHeld: evenHeld) { state in
            guard !state.hydrating.running else { return false }
            state.hydrating.running = true
            return true
        }
        // Read once the fill is claimed, since the one it waited for may have changed it.
        let hydration = adopted ?? self.hydration
        try await fill(adopting: adopted) { try await Self.hydrate($0, hydration) }
    }

    private static func hydrate(_ copy: WorkingCopy, _ hydration: CopyHydration) async throws {
        _ = try await copy.hydrate(types: hydration.types, tier: hydration.tier, edgeTypes: hydration.edgeTypes)
    }

    /// Downloads every item the copy holds again, in place, keeping everything not sent yet.
    ///
    /// Call it when the person asks to download everything again. ``WorkingCopy/downloadAgain()`` says what stays and
    /// which calls throw meanwhile. A drain or a fill the driver is running ends first, and nothing is sent until the
    /// download has ended, however it ends.
    ///
    /// While it runs, show ``CopyUpdate/fill`` as its progress. A ``LiveList`` and a ``LiveQuery`` keep their rows and
    /// read again by themselves; a query of a view's items or of edges has its ``LiveQuery/error`` set until then.
    ///
    /// Cancel the task to stop it. The copy then answers from every item it held, and the driver soon carries on by
    /// itself, for its ``hydration``, as it does after a lost connection. Calls made at once share one download, which
    /// goes on until each is canceled. ``hold()`` and ``close()`` wait for it to end.
    ///
    /// Throws `closed` while the driver is held, closing or closed, and what the download throws:
    /// - ``MarfaError/isTransient``: the server can't be reached, or can't answer for now. A download that had not begun
    ///   changed nothing; the driver carries on with one that had.
    /// - ``MarfaError/isKeyRefusal``: the person signs in again, and the app calls ``use(_:)``.
    /// - ``MarfaError/isHydrationNeeded``: only a fill that empties the copy first will do, such as when the key reaches
    ///   other items now, or the server was restored or replaced. Call ``hydrate(_:)`` to start it at once; it keeps
    ///   everything not sent. The driver starts it by itself only once ``CopyConnection/needsHydration(_:)`` shows,
    ///   which it does not while a copy the refusal left whole goes on following.
    public func downloadAgain() async throws {
        let fromDrain = insideDrain
        var joined: Int?
        var shared: Result<Void, any Error>?
        try await waitToFill { state in
            let first = joined ?? state.hydrating.downloads + (state.hydrating.downloading ? 0 : 1)
            joined = first
            if let ended = state.hydrating.downloaded, ended.download >= first {
                shared = ended.outcome
                return true
            }
            guard !state.hydrating.running, fromDrain || !state.draining.running else { return false }
            state.hydrating.running = true
            state.hydrating.downloading = true
            state.hydrating.downloads += 1
            return true
        }
        if let shared { return try shared.get() }
        try await fill(adopting: nil) { _ = try await $0.downloadAgain() }
    }

    // `claim` takes what it waited for in the step that finds it free.
    private func waitToFill(evenHeld: Bool = false, _ claim: (inout State) -> Bool) async throws {
        var refusal: MarfaError?
        await withTaskCancellationHandler {
            await waitUntil { state in
                if state.closing || state.closed {
                    refusal = .closed(message: "the driver is closed")
                } else if state.holds > 0, !evenHeld {
                    refusal = .closed(message: "the driver is held")
                } else if Task.isCancelled {
                    refusal = .canceled(message: "the call was canceled")
                }
                return refusal != nil || claim(&state)
            }
        } onCancel: {
            Self.wake(state.withLock { $0.idleWaiters.drain() })
        }
        if let refusal { throw refusal }
    }

    // Runs with `hydrating.running` claimed.
    private func fill(adopting hydration: CopyHydration?, _ work: (WorkingCopy) async throws -> Void) async throws {
        let retry = state.withLock { state in
            defer {
                state.hydrating.retry = nil
                state.hydrating.retryAt = nil
            }
            return state.hydrating.retry
        }
        retry?.cancel()
        let key = copy.lifecycle.keyEpoch
        do {
            try await work(copy)
        } catch {
            await filled(.failure(error), adopting: hydration, key: key)
            throw error
        }
        await filled(.success(()), adopting: hydration, key: key)
    }

    private func hydrateIfNeeded(retryingNow: Bool = false) {
        // A fill begun during a key change is refused `keyChanging` and waited out; the change's end asks again.
        guard copy.lifecycle.keyEpoch >= 0 else { return }
        let wait = state.withLock { state -> Duration? in
            guard !state.closing, !state.signingOut, state.holds == 0, !state.hydrating.running, !state.keyRefused
            else { return nil }
            // Not the connection the driver last heard: one behind the copy would empty a copy a fill just made whole.
            if retryingNow {
                guard copy.lifecycle.needsHydration else { return nil }
            } else {
                guard case .needsHydration = copy.lifecycle.connection else { return nil }
            }
            if let notBefore = state.hydrating.notBefore, clock.now < notBefore {
                let scheduled = state.hydrating.retry != nil && state.hydrating.retryAt == notBefore
                return scheduled ? nil : notBefore
            }
            state.hydrating.running = true
            state.hydrating.own = Task { [hydration = state.hydration] in
                try? await self.fill(adopting: nil) { try await Self.hydrate($0, hydration) }
            }
            return nil
        }
        if let wait { scheduleHydrationRetry(until: wait) }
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

    // `key` is the copy's key epoch as the fill began: a refusal of a key since replaced holds nothing back.
    private func filled(_ outcome: Result<Void, any Error>, adopting hydration: CopyHydration?, key: Int) async {
        var refusalMoved = false
        var downloaded = false
        let waiters = state.withLock { state in
            let wasRefused = state.keyRefused
            state.hydrating.running = false
            let own = state.hydrating.own.take() != nil
            downloaded = state.hydrating.downloading
            state.hydrating.downloading = false
            // A canceled one is not shared: a call still waiting for it downloads for itself.
            let canceled = if case .failure(MarfaError.canceled) = outcome { true } else { false }
            if downloaded, !canceled { state.hydrating.downloaded = (state.hydrating.downloads, outcome) }
            defer {
                state.idleWaiters = []
                refusalMoved = state.keyRefused != wasRefused
            }
            switch outcome {
            case .success:
                if let hydration { state.hydration = hydration }
                state.hydrating.attempts = 0
                state.hydrating.notBefore = clock.now + pace.firstHydrationWait
            // Stopped by the driver, or with the sign-out it ran for: the driver carries on from there without a wait.
            case .failure where canceled && (own || state.signingOut): break
            case .failure(let error):
                let refusal = error as? MarfaError
                if refusal?.isKeyRefusal == true {
                    if copy.lifecycle.keyEpoch == key { state.hydrating.refusedKey = key }
                    return state.idleWaiters
                }
                if case .closed? = refusal { return state.idleWaiters }
                // A copy that is not whole refuses a download without asking the server, so a wait begun goes on.
                if downloaded, refusal?.isHydrationNeeded == true, let until = state.hydrating.notBefore,
                    clock.now < until
                {
                    return state.idleWaiters
                }
                state.hydrating.attempts += 1
                let backoff = min(
                    pace.firstHydrationWait * (1 << min(state.hydrating.attempts - 1, 30)), pace.mostHydrationWait)
                var wait = backoff
                if case .rateLimited(_, _, let seconds?, _)? = refusal { wait = max(wait, .seconds(seconds)) }
                state.hydrating.notBefore = clock.now + wait
            }
            return state.idleWaiters
        }
        Self.wake(waiters)
        hydrateIfNeeded()
        // The core refuses a drain while the copy is not whole, so writes queued meanwhile wait for this one. A fill the
        // app asked for and canceled tells nothing of the copy it left; the refusal of this drain does.
        if downloaded || hydration != nil || (try? outcome.get()) != nil { scheduleDrain(after: .zero) }
        if refusalMoved { await readCounts() }
    }

    // MARK: Writing

    /// Gives the copy a new sign-in or key, as ``WorkingCopy/use(_:)`` does, and starts hydrating and draining again.
    ///
    /// A fill the driver started by itself stops, as ``close()`` says, and goes on with the new key. One the app called,
    /// or a sign-out that sends first, ends first, unless its task is canceled.
    public func use(_ server: Server) async throws {
        try await copy.use(server)
        let refusalMoved = state.withLock { state -> Bool in
            let wasRefused = state.keyRefused
            state.hydrating.startAgain()
            return state.keyRefused != wasRefused
        }
        hydrateIfNeeded()
        scheduleDrain(after: .zero)
        if refusalMoved { await readCounts() }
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
    /// The driver clears the write once it is accepted, merged or conflicted, unless it was made with
    /// ``AnsweredWrites/clearedByApp``; to read its answer otherwise, make it with ``writeKeepingAnswer(_:)``. While the
    /// driver is held the write queues and is not sent. Throws `closed` once the driver is closing, closed or signing out.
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
        state.withLock { $0.draining.writes += 1 }
        await readCounts()
        scheduleDrain(after: pace.drainDelay)
    }

    // MARK: Draining

    // Each call restarts the wait, so a burst of writes leads to one drain after the last of them.
    private func scheduleDrain(after wait: Duration) {
        state.withLock { state in
            guard !state.closed, state.holds == 0 else { return }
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
            guard !state.closed, state.holds == 0 else { return false }
            guard !state.draining.running else {
                state.draining.again = true
                return false
            }
            state.draining.running = true
            state.draining.again = false
            return true
        }
        guard claimed else { return }
        await drainRounds()
    }

    // Runs with `draining.running` claimed, and gives it up in the same step that finds nothing more to do, so a drain
    // asked for meanwhile is never lost and no two drains run at once. While closing or signing out, a bare ask is
    // ignored: writes are refused then, so a hook that asks on every round cannot keep the loop going.
    private func drainRounds(signingOut: Bool = false) async {
        while true {
            let writesBefore = state.withLock { $0.draining.writes }
            let drained = await drainOnce(signingOut: signingOut)
            let released = await releaseSpentKeys(afterDrain: drained)
            let (again, recount, waiters) = state.withLock { state in
                let asked =
                    state.closing || state.signingOut
                    ? state.draining.writes != writesBefore : state.draining.again
                let again = (asked || released) && (signingOut || state.holds == 0) && !state.closed
                state.draining.again = false
                guard !again else { return (true, false, [CheckedContinuation<Bool, Never>]()) }
                state.draining.running = false
                defer {
                    state.draining.recount = false
                    state.idleWaiters = []
                }
                return (false, state.draining.recount, state.idleWaiters)
            }
            Self.wake(waiters)
            if recount { await readCounts() }
            if !again { return }
        }
    }

    // Whether the copy ran the drain.
    private func drainOnce(signingOut: Bool) async -> Bool {
        let may = state.withLock { state -> Bool in
            if state.closed { return false }
            if signingOut { return true }
            if state.keyRefused || state.hydrating.downloading { return false }
            return !state.signingOut && state.holds == 0
        }
        guard may, let report = try? await copy.queue.drain() else { return false }
        guard let afterDrain else { return true }
        let round = state.withLock { state -> Int in
            state.draining.rounds += 1
            state.draining.settling = state.draining.rounds
            return state.draining.rounds
        }
        await Self.$settling.withValue(DrainRound(driver: ObjectIdentifier(self), round: round)) {
            await afterDrain(report)
        }
        state.withLock { $0.draining.settling = nil }
        return true
    }

    // Sign-out drains when the app answers `sendFirst`, whatever else stops the driver draining.
    func drainForSignOut() async {
        // The core refuses to drain a copy that is not whole, and the driver fills none by itself meanwhile.
        await waitUntil { !$0.hydrating.running }
        if let held = try? await copy.status().hydration, held != .complete {
            try? await hydrate(adopting: nil, evenHeld: true)
        }
        await waitUntil { state in
            guard !state.draining.running, !state.hydrating.downloading else { return false }
            state.draining.running = true
            state.draining.again = false
            return true
        }
        await drainRounds(signingOut: true)
    }

    // A drain that did not run reached nothing, so nothing is released after it: a release there would only shorten
    // the time the app has to name a write it gave up on.
    private func releaseSpentKeys(afterDrain drained: Bool) async -> Bool {
        guard let writes = await readCounts(), drained else { return false }
        var claimed = false
        var released = false
        for write in writes {
            guard case .blocked(.keySpent, _)? = write.verdict else { continue }
            // The veto is checked and the claim made in one step, so a write named before it is never released.
            let ours = state.withLock { state -> Bool in
                guard !state.released.contains(write.id), !state.neverReleased.contains(write.id) else { return false }
                state.released.insert(write.id)
                state.releasedFrom[write.id] = write.idempotencyKey
                return true
            }
            guard ours else { continue }
            claimed = true
            do {
                if try await copy.queue.release(write.id, ifBlockedFor: .keySpent) {
                    released = true
                } else {
                    state.withLock { _ = $0.releasedFrom.removeValue(forKey: write.id) }
                }
            } catch {
                state.withLock { state in
                    state.released.remove(write.id)
                    state.releasedFrom[write.id] = nil
                }
            }
        }
        if claimed { await readCounts() }
        return released
    }

    /// Sends the queue once and answers the counts.
    ///
    /// A drain already running is not run beside: the call asks it to drain once more and waits for it. While the
    /// driver is held or a ``downloadAgain()`` runs it sends nothing, and from `afterDrain` it only asks for another
    /// drain, which runs only while the driver is not closing or signing out.
    @discardableResult
    public func sendNow() async -> SyncCounts {
        if insideDrain {
            state.withLock { $0.draining.again = true }
            return counts
        }
        var asked = false
        var ours = false
        await waitUntil { state in
            if state.closed || state.holds > 0 { return true }
            if state.draining.running {
                if !asked {
                    state.draining.again = true
                    asked = true
                }
                return false
            }
            if asked { return true }
            state.draining.running = true
            state.draining.again = false
            ours = true
            return true
        }
        if ours { await drainRounds() }
        return counts
    }

    // MARK: Holding

    /// Stops the driver sending, filling and following until ``resume()``, for an app that reads the copy as it stands.
    ///
    /// It returns once a running drain, with its `afterDrain`, and a running fill have ended, and the driver's
    /// ``WorkingCopy/updates()`` sequence is released; the copy stops following once the app releases its own too.
    ///
    /// A fill the driver started by itself stops, as ``close()`` says, and ``resume()`` carries it on. Until then a copy
    /// that was filling is not whole. One the app called ends first, unless its task is canceled.
    ///
    /// Writes through the driver still queue. ``sendNow()`` and ``catchUpNow()`` do nothing meanwhile, and platform
    /// signals are ignored. ``close()`` and signing out still work, and a sign-out the app answers `sendFirst` drains,
    /// after finishing a copy that is not whole.
    ///
    /// Holds nest: each call needs its own ``resume()``. Called from `afterDrain`, it does not wait for that drain.
    public func hold() async {
        let (following, retry, own) = state.withLock { state in
            state.holds += 1
            state.draining.timer?.cancel()
            state.draining.timer = nil
            defer {
                state.following = nil
                state.hydrating.retry = nil
                state.hydrating.retryAt = nil
            }
            return (state.following, state.hydrating.retry, state.hydrating.own)
        }
        own?.cancel()
        retry?.cancel()
        following?.cancel()
        await following?.value
        let fromDrain = insideDrain
        await waitUntil { state in (fromDrain || !state.draining.running) && !state.hydrating.running }
    }

    /// Ends one ``hold()``, and after the last one starts following, draining and filling again.
    ///
    /// The driver drains at once, and fills if the copy needs it. A call with no hold to end does nothing.
    public func resume() {
        let resuming = state.withLock { state -> Bool in
            guard state.holds > 0 else { return false }
            state.holds -= 1
            return state.holds == 0 && !state.closing && !state.closed
        }
        guard resuming else { return }
        follow()
        scheduleDrain(after: .zero)
        hydrateIfNeeded()
    }

    // MARK: Catching up

    /// Sends the queue, then asks the server for what changed, or hydrates when the copy needs it.
    ///
    /// Answers the time the copy last caught up, or `nil` when it could not, when it hydrates instead, when another
    /// call is already catching up, when the server refused the key, or while the driver is held.
    @discardableResult
    public func catchUpNow() async -> Date? {
        guard await catchUp() else { return nil }
        return try? await copy.status().lastSynced
    }

    // Says whether the copy caught up.
    private func catchUp() async -> Bool {
        let connection = state.withLock { state -> CopyConnection? in
            guard !state.closed, state.holds == 0, !state.catchingUp else { return nil }
            state.catchingUp = true
            return state.connection
        }
        guard let connection else { return false }
        defer {
            let again = state.withLock { state in
                defer { (state.catchingUp, state.catchUpAgain) = (false, false) }
                return state.catchUpAgain
            }
            if again { Task { await catchUp() } }
        }
        await sendNow()
        switch connection {
        case .keyRefused, .closed: return false
        case .needsHydration:
            state.withLock { $0.hydrating.notBefore = nil }
            hydrateIfNeeded()
            return false
        case .offline where copy.lifecycle.needsHydration:
            state.withLock { $0.hydrating.notBefore = nil }
            hydrateIfNeeded(retryingNow: true)
            return false
        default:
            return (try? await copy.catchUp()) != nil
        }
    }

    func hear(_ signal: PlatformSignal) async {
        switch signal {
        case .resigned: await sendNow()
        case .reachable:
            let running = state.withLock { state in
                state.catchUpAgain = state.catchingUp
                return state.catchingUp
            }
            if !running { _ = await catchUp() }
        }
    }

    func hear(_ route: NetworkRoute?) {
        state.withLock { state in
            // A change during the wait does not start it again, or a network that keeps changing would never catch up.
            guard state.routes.hear(route), !state.closed, state.routeSettling == nil else { return }
            state.routeSettling = Task { [weak self, clock, pace] in
                do { try await clock.sleep(for: pace.routeSettle) } catch { return }
                guard let self else { return }
                self.state.withLock { $0.routeSettling = nil }
                await hear(.reachable)
            }
        }
    }

    // MARK: Closing

    /// Stops the driver and closes the copy.
    ///
    /// The driver takes no new write from the moment this starts. Every write it took is already in the copy's queue.
    /// A drain already running ends first, running again only for writes made through the driver meanwhile. A call made
    /// while another is closing waits for it.
    ///
    /// A fill the driver started by itself stops, and the next driver over the store carries it on. It stops once the
    /// server has answered the requests under way, which are several as a fill starts; canceling this call does not
    /// shorten that. A fill the app called, or a sign-out that sends first, ends first, unless its task is canceled.
    ///
    /// Called from `afterDrain`, it starts the close and returns before the copy is closed, since the close waits for
    /// the drain running the hook.
    public func close() async {
        let (closing, own) = state.withLock { state -> (Task<Void, Never>, Task<Void, Never>?) in
            if let closing = state.closeTask { return (closing, nil) }
            state.closing = true
            let closing = Task { await self.performClose() }
            state.closeTask = closing
            return (closing, state.hydrating.own)
        }
        own?.cancel()
        if insideDrain { return }
        await closing.value
    }

    private func performClose() async {
        await waitUntil { !$0.draining.running }
        let (tasks, watchers, sinks, waiters) = state.withLock { state in
            state.closed = true
            let tasks = [state.following, state.hydrating.retry, state.draining.timer, state.routeSettling]
                .compactMap { $0 }
            let sinks = Array(state.countSinks.values)
            state.countSinks = [:]
            defer { state.idleWaiters = [] }
            return (tasks, state.watchers, sinks, state.idleWaiters)
        }
        Self.wake(waiters)
        for task in tasks { task.cancel() }
        for watcher in watchers { watcher.stop() }
        for sink in sinks { sink.finish() }
        await copy.close()
    }

    func beginSigningOut() throws {
        let own = try state.withLock { state in
            guard !state.closing, !state.closed, !state.signingOut else {
                throw MarfaError.closed(message: "the driver is closed or already signing out")
            }
            state.signingOut = true
            return state.hydrating.own
        }
        own?.cancel()
    }

    func endSigningOut() {
        state.withLock { $0.signingOut = false }
        // A drain that came due while signing out sent nothing, so text saved meanwhile would wait for the next write.
        scheduleDrain(after: .zero)
        hydrateIfNeeded()
    }

    func savingText<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        state.withLock { $0.savingText += 1 }
        defer { state.withLock { $0.savingText -= 1 } }
        return try await body()
    }
}
