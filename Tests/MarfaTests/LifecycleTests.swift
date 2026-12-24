import Dispatch
import Foundation
import MarfaCore
import MarfaTestSupport
import Synchronization
import Testing

@testable import Marfa

final class Updates: Sendable {
    private final class Log: Sendable {
        let updates = Mutex<[CopyUpdate]>([])
        let ended = Mutex(false)
    }

    private let log: Log
    private let listening: Task<Void, Never>

    init(_ sequence: CopyUpdates) {
        let log = Log()
        self.log = log
        listening = Task {
            for await update in sequence { log.updates.withLock { $0.append(update) } }
            log.ended.withLock { $0 = true }
        }
    }

    var all: [CopyUpdate] { log.updates.withLock { $0 } }
    var connection: CopyConnection? { all.last?.connection }
    var ended: Bool { log.ended.withLock { $0 } }

    var namedItems: [String] {
        all.flatMap { update -> [String] in
            if case .parts(let parts) = update.reread { parts.rows.items } else { [] }
        }
    }

    func isTold(_ sync: String) -> Bool { !all.isEmpty && all.last?.lastSynced == ItemDate.utcTime(sync) }

    func cancel() { listening.cancel() }
}

@Suite(.timeLimit(.minutes(1)))
struct ALifecycle {
    static let offline = MarfaCore.MarfaError.Network(message: "offline")

    static func copy(_ core: FakeCore, _ clock: ManualClock) -> WorkingCopy {
        WorkingCopy(holder: CoreHolder(core), hasServer: true, syncPace: .tellingAtOnce, refillClock: .init(clock))
    }

    static func wait(_ clock: ManualClock, after count: Int) async throws -> Duration {
        try await eventually("a wait was asked for") { clock.requested.count > count && clock.waiting > 0 }
        return clock.requested[count]
    }

    static func catchUps(_ core: FakeCore) -> Int { core.state.withLock { $0.catchUps } }

    static func report(undelivered: UInt64, retryAfterSeconds: UInt64?) -> MarfaCore.DrainReport {
        MarfaCore.DrainReport(
            answered: 0, held: 0, undelivered: undelivered, unsent: 0, unmade: 0, unavailable: nil, verdicts: [],
            stopped: nil, unclaimedSources: [], retryAfterSeconds: retryAfterSeconds)
    }

    static func applied(_ itemId: String, _ cursor: Int = 1) -> MarfaCore.Change {
        .applied(event: "item.updated", itemId: itemId, edgeId: nil, cursor: "\(cursor)")
    }

    // MARK: Starting

    @Test func aCopyThatReachesItsServerIsFollowingOnceItsFirstCatchUpSucceeds() async throws {
        let core = FakeCore.writer()
        core.state.withLock { $0.pullsAt = "2026-10-31T09:15:02.123Z" }
        let copy = Self.copy(core, ManualClock())
        let updates = Updates(copy.updates())
        try await eventually("following") { updates.connection == .following }
        #expect(updates.all.first?.reread == .everything)
        #expect(Self.catchUps(core) == 1)
        @Sendable func isTheSync(_ date: Date?) -> Bool {
            date.map { abs($0.timeIntervalSince1970 - 1_793_438_102.123) < 0.000_5 } ?? false
        }
        try await eventually("the sync time") { isTheSync(updates.all.last?.lastSynced) }
        #expect(isTheSync(try await copy.status().lastSynced))
        await copy.close()
    }

    @Test func aCopyWithoutAServerIsLocalAndAsksNothing() async throws {
        let core = FakeCore.writer()
        let copy = WorkingCopy(
            holder: CoreHolder(core), hasServer: false, syncPace: .tellingAtOnce, refillClock: .init(ManualClock()))
        let updates = Updates(copy.updates())
        try await eventually("the first update") { !updates.all.isEmpty }
        #expect(updates.connection == .local)
        #expect(Self.catchUps(core) == 0)
        await copy.close()
    }

    @Test func aCopyWithNoHydrationWaitsForOneAndFollowsOnceItCompletes() async throws {
        let core = FakeCore.writer()
        core.state.withLock {
            $0.hydration = .never
            $0.hydrationCompletes = true
        }
        let copy = Self.copy(core, ManualClock())
        let updates = Updates(copy.updates())
        try await eventually("waiting for a hydration") { updates.connection == .needsHydration(nil) }
        #expect(Self.catchUps(core) == 0)
        _ = try await copy.hydrate(types: ["app.test.entry"], tier: .all)
        try await eventually("following") { updates.connection == .following }
        await copy.close()
    }

    // MARK: The last sync

    static let syncs = ["2026-10-31T09:15:02.123Z", "2026-10-31T09:17:02.123Z", "2026-10-31T09:19:02.123Z"]

    static func statuses(_ core: FakeCore) -> Int { core.state.withLock { $0.statuses } }

    static func synced(_ clock: ManualClock = ManualClock()) async throws -> (FakeCore, WorkingCopy, [Updates]) {
        let core = FakeCore.writer()
        core.state.withLock { $0.pullsAt = syncs[0] }
        let copy = copy(core, clock)
        let followers = (0..<4).map { _ in Updates(copy.updates()) }
        try await eventually("the first sync was told") { followers.allSatisfy { $0.isTold(syncs[0]) } }
        return (core, copy, followers)
    }

    @Test func eachPullReadsTheStatusOnceForEveryFollower() async throws {
        let (core, copy, followers) = try await Self.synced()
        let slow = copy.updates()
        let before = Self.statuses(core)
        for (pull, sync) in Self.syncs.dropFirst().enumerated() {
            core.state.withLock {
                $0.pullsAt = sync
                $0.caughtUp.applied = 1
                $0.changedItems.append("itm\(pull)")
            }
            _ = try await copy.catchUp()
            try await eventually("every follower was told") { followers.allSatisfy { $0.isTold(sync) } }
        }
        #expect(Self.statuses(core) == before + 2)

        let late = Updates(slow)
        try await eventually("a slower follower was told") { late.isTold(Self.syncs[2]) }
        #expect(Self.statuses(core) == before + 2)
        await copy.close()
    }

    @Test func serverEventsReadTheStatusOnceForEveryFollowerEachTimeItIsDue() async throws {
        let clock = ManualClock()
        let (core, copy, followers) = try await Self.synced(clock)
        let before = Self.statuses(core)
        for (event, sync) in Self.syncs.enumerated() {
            core.state.withLock { $0.syncedAt = sync }
            await core.change(0, Self.applied("due\(event)"))
            try await eventually("the sync was told") {
                followers.allSatisfy { $0.isTold(sync) && $0.namedItems.contains("due\(event)") }
            }
            await core.change(0, Self.applied("early\(event)"))
            try await eventually("the event was told") {
                followers.allSatisfy { $0.namedItems.contains("early\(event)") }
            }
            clock.advance(by: .seconds(30))
        }
        #expect(Self.statuses(core) == before + 3)
        await copy.close()
    }

    @Test func aFollowerThatJoinsWhileAnotherRestsIsToldTheSync() async throws {
        let core = FakeCore.writer()
        core.state.withLock { $0.pullsAt = Self.syncs[0] }
        let clock = ManualClock()
        let copy = WorkingCopy(holder: CoreHolder(core), hasServer: true, refillClock: .init(clock))
        let resting = Updates(copy.updates())
        try await eventually("the first update") { resting.all.count == 1 }
        try await eventually("the first pull ended") { copy.lifecycle.connection == .following }

        let joined = Updates(copy.updates())
        try await eventually("the joined follower was told") {
            clock.advance(by: .milliseconds(100))
            return joined.isTold(Self.syncs[0])
        }
        await copy.close()
    }

    @Test func aStatusReadThatFailsTellsTheLastSyncKnownAndIsNotKept() async throws {
        let (core, copy, followers) = try await Self.synced()
        let slow = copy.updates()
        core.state.withLock {
            $0.pullsAt = Self.syncs[1]
            $0.statusFails = .Store(message: "busy")
            $0.caughtUp.applied = 1
            $0.changedItems.append("itm1")
        }
        _ = try await copy.catchUp()
        try await eventually("the change was told") { followers.allSatisfy { $0.namedItems == ["itm1"] } }
        #expect(followers.allSatisfy { $0.isTold(Self.syncs[0]) })

        core.state.withLock { $0.statusFails = nil }
        let late = Updates(slow)
        try await eventually("a slower follower read it again") { late.isTold(Self.syncs[1]) }
        await copy.close()
    }

    @Test func aCatchUpThatEndsDuringAKeyChangeTellsItsSync() async throws {
        let (core, copy, followers) = try await Self.synced()
        copy.lifecycle.keyWillChange()
        core.state.withLock {
            $0.pullsAt = Self.syncs[1]
            $0.caughtUp.applied = 1
        }
        _ = try await copy.catchUp()
        try await eventually("the sync was told") { followers.allSatisfy { $0.isTold(Self.syncs[1]) } }
        await copy.close()
    }

    // MARK: Restarting

    @Test func aServerAbsentForLongIsAskedFurtherApartAndFollowedOnlyOnceACatchUpSucceeds() async throws {
        let core = FakeCore.writer()
        core.state.withLock { $0.catchUpFails = Self.offline }
        let clock = ManualClock()
        let copy = Self.copy(core, clock)
        let updates = Updates(copy.updates())
        try await eventually("offline") { updates.connection == .offline(.network(message: "offline")) }

        var waits: [Duration] = []
        for attempt in 0..<9 {
            let wait = try await Self.wait(clock, after: attempt)
            waits.append(wait)
            clock.advance(by: wait)
            try await eventually("the catch-up was made again") { Self.catchUps(core) == attempt + 2 }
        }
        #expect(waits == [5, 10, 20, 40, 80, 160, 300, 300, 300].map { Duration.seconds($0) })
        #expect(!updates.all.contains { $0.connection == .following }, "a copy that never reached its server followed")

        core.state.withLock { $0.catchUpFails = nil }
        clock.advance(by: try await Self.wait(clock, after: 9))
        try await eventually("following once a catch-up succeeded") { updates.connection == .following }

        clock.advance(by: .seconds(300))
        await core.fail(0, with: .Io(message: "disk"))
        try await eventually("offline again") { updates.connection == .offline(.io(message: "disk")) }
        #expect(try await Self.wait(clock, after: 10) == .seconds(5))
        clock.advance(by: .seconds(5))
        try await eventually("following again") { updates.connection == .following }
        try await eventually("the place was taken") { core.places.count == 2 }
        await copy.close()
    }

    @Test func aRateLimitIsWaitedOutForAtLeastTheTimeItNames() async throws {
        let core = FakeCore.writer()
        core.state.withLock {
            $0.catchUpFails = .RateLimited(
                code: "rate_limited", message: "slow down", retryAfterSeconds: 120,
                server: nil)
        }
        let clock = ManualClock()
        let copy = Self.copy(core, clock)
        let updates = Updates(copy.updates())
        #expect(try await Self.wait(clock, after: 0) == .seconds(120))
        clock.advance(by: .seconds(119))
        #expect(Self.catchUps(core) == 1)
        core.state.withLock { $0.catchUpFails = nil }
        clock.advance(by: .seconds(1))
        try await eventually("following") { updates.connection == .following }

        core.state.withLock { $0.drained = Self.report(undelivered: 1, retryAfterSeconds: 60) }
        await core.change(0, .queueDrained(report: Self.report(undelivered: 1, retryAfterSeconds: 60), cursor: "2"))
        #expect(try await Self.wait(clock, after: 1) == .seconds(60))
        clock.advance(by: .seconds(60))
        try await eventually("drained again") { core.state.withLock { $0.drains } == 1 }
        #expect(try await Self.wait(clock, after: 2) == .seconds(60))
        core.state.withLock { $0.drained = Self.report(undelivered: 0, retryAfterSeconds: nil) }
        clock.advance(by: .seconds(60))
        try await eventually("drained once more") { core.state.withLock { $0.drains } == 2 }
        try await eventually("no drain waits") { clock.waiting == 0 }
        await copy.close()
    }

    @Test func aDrainTheRenewerRefusedIsTriedAgainAfterABackedOffWaitUntilItDeliversTheQueue() async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let copy = Self.copy(core, clock)
        let updates = Updates(copy.updates())
        try await eventually("following") { updates.connection == .following }

        core.state.withLock { $0.drainFails = .RenewalRefused(reason: .refused, message: "refused") }
        await #expect(throws: Marfa.MarfaError.renewalRefused(reason: .refused, message: "refused")) {
            try await copy.queue.drain()
        }
        #expect(try await Self.wait(clock, after: 0) == .seconds(5))
        #expect(core.state.withLock { $0.drains } == 1, "the retry waits for its time")
        clock.advance(by: .seconds(5))
        try await eventually("tried again") { core.state.withLock { $0.drains } == 2 }
        #expect(try await Self.wait(clock, after: 1) == .seconds(10), "a repeated refusal waits longer")

        core.state.withLock {
            $0.drainFails = nil
            $0.drained = Self.report(undelivered: 0, retryAfterSeconds: nil)
        }
        clock.advance(by: .seconds(10))
        try await eventually("the queue drained") { core.state.withLock { $0.drains } == 3 }
        try await eventually("no drain waits") { clock.waiting == 0 }
        #expect(updates.connection == .following)
        await copy.close()
    }

    @Test(arguments: ["instance_changed", "reach_changed", "slice_changed"])
    func aDrainTheServerEndedTheCopyForNeedsAHydrationAtOnce(reason: String) async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let copy = Self.copy(core, clock)
        let updates = Updates(copy.updates())
        try await eventually("following") { updates.connection == .following }

        core.state.withLock { $0.drainFails = .CopyExpired(reason: reason, message: "ended", server: nil) }
        let refusal = await #expect(throws: Marfa.MarfaError.self) { try await copy.queue.drain() }
        let ended = try #require(refusal)
        #expect(ended.isHydrationNeeded)
        try await eventually("needs a hydration") { updates.connection == .needsHydration(ended) }
        await copy.close()
    }

    @Test func aRefusedKeyIsNotAskedAgainUntilAKeyChangeWhichCatchesUpAtOnce() async throws {
        let old = FakeCore.writer()
        let new = FakeCore.writer()
        let clock = ManualClock()
        let copy = WorkingCopy(
            holder: CoreHolder(old, reopen: { _ in new }), hasServer: true, syncPace: .tellingAtOnce,
            refillClock: .init(clock))
        let updates = Updates(copy.updates())
        try await eventually("following") { updates.connection == .following }

        await old.change(
            0,
            .watchFailed(
                reason: .Unauthorized(code: "unauthorized", message: "no", server: nil),
                cursor: "3"))
        try await eventually("key refused") {
            updates.connection == .keyRefused(.unauthorized(code: "unauthorized", message: "no", server: nil))
        }
        #expect(clock.waiting == 0, "a refused key was asked again")

        try await copy.use(.stub("new-key"))
        try await eventually("following with the new key") { updates.connection == .following }
        #expect(Self.catchUps(new) == 1)
        await copy.close()
    }

    @Test func aKeyChangeWhileWaitingToAskAgainAsksAtOnceWithTheNewKey() async throws {
        let old = FakeCore.writer()
        old.state.withLock { $0.catchUpFails = Self.offline }
        let new = FakeCore.writer()
        let clock = ManualClock()
        let copy = WorkingCopy(
            holder: CoreHolder(old, reopen: { _ in new }), hasServer: true, syncPace: .tellingAtOnce,
            refillClock: .init(clock))
        let updates = Updates(copy.updates())
        _ = try await Self.wait(clock, after: 0)

        try await copy.use(.stub("new-key"))
        try await eventually("following with the new key") { updates.connection == .following }
        #expect(Self.catchUps(new) == 1)
        try await eventually("the old wait ended") { clock.waiting == 0 }
        clock.advance(by: .seconds(300))
        #expect(Self.catchUps(old) == 1, "the old key's wait asked again")
        await copy.close()
    }

    @Test func aStopThatMayNotMendIsAskedEveryFiveMinutesAndAServerEventDoesNotShowItFollowing() async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let copy = Self.copy(core, clock)
        let updates = Updates(copy.updates())
        try await eventually("following") { updates.connection == .following }

        await core.change(
            0,
            .watchFailed(
                reason: .Server(
                    status: 400, code: "bad_request", message: "no", details: nil,
                    server: nil), cursor: "3"))
        let stopped = CopyConnection.stopped(
            .server(
                status: 400, code: "bad_request", message: "no", details: nil,
                server: nil))
        try await eventually("stopped") { updates.connection == stopped }
        #expect(try await Self.wait(clock, after: 0) == .seconds(300))

        await core.change(0, Self.applied("a"))
        try await eventually("the event's row was named") { updates.namedItems.contains("a") }
        #expect(updates.connection == stopped, "a server event showed a stopped follow as following")

        clock.advance(by: .seconds(300))
        try await eventually("following once the catch-up succeeded") { updates.connection == .following }
        #expect(Self.catchUps(core) == 2)
        await copy.close()
    }

    @Test func rowsMovedForReadOnlyAreNamedByTheChangesNotByTheEventThatToldThem() async throws {
        let core = FakeCore.writer()
        let copy = Self.copy(core, ManualClock())
        let updates = Updates(copy.updates())
        try await eventually("following") { updates.connection == .following }

        core.state.withLock { $0.changedItems.append("a") }
        await core.change(0, .applied(event: "item.updated", itemId: nil, edgeId: nil, cursor: "2"))
        try await eventually("the moved row was named") { updates.namedItems.contains("a") }
        await copy.close()
    }

    @Test func aCopyWhoseStreamTheCoreEndedStillHearsItsOwnWritesAndJoinsTheWatchAgainOnceACatchUpSucceeds()
        async throws
    {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let copy = Self.copy(core, clock)
        var updates = copy.updates().makeAsyncIterator()
        var update = await updates.next()
        while update?.connection != .following { update = await updates.next() }

        await core.fail(0, with: .Io(message: "disk"))
        while update?.connection != .offline(.io(message: "disk")) { update = await updates.next() }
        try await eventually("the stream was let go") { copy.feed.count == 0 }

        let own: [(Marfa.Change.Origin, Reread)] = [
            (.local(.createItem), .parts(Reread.Parts(queue: true))),
            (.refreshed(.viewWritten), .parts(Reread.Parts(views: true))),
            (.refreshed(.forgotten), .parts(Reread.Parts(queue: true))),
        ]
        for (origin, reread) in own {
            copy.announce(Marfa.Change(origin: origin, itemId: nil, edgeId: nil))
            let heard = try #require(await updates.next(), "\(origin)")
            #expect(heard.reread == reread, "\(origin)")
            #expect(heard.connection == .offline(.io(message: "disk")))
        }

        clock.advance(by: try await Self.wait(clock, after: 0))
        while update?.connection != .following { update = await updates.next() }
        try await eventually("the watch was joined again") { core.places.count == 2 && copy.feed.count == 1 }
        copy.announce(Marfa.Change(origin: .refreshed(.catalog), itemId: nil, edgeId: nil))
        #expect(await updates.next()?.reread == .parts(Reread.Parts(catalog: true)))
        await copy.close()
    }

    @Test func aReaderWhoseStreamTheCoreEndedIsStoppedAndTakesItAgainAfterAWait() async throws {
        let core = FakeCore.reader()
        let clock = ManualClock()
        let copy = WorkingCopy(
            holder: CoreHolder(core), hasServer: false, syncPace: .tellingAtOnce, refillClock: .init(clock))
        let updates = Updates(copy.updates())
        try await eventually("watching the writer's saves") { updates.connection == .local && core.places.count == 1 }

        core.state.withLock { $0.watchRefused = .Io(message: "disk") }
        await core.fail(0, with: .Io(message: "disk"))
        try await eventually("stopped") { updates.connection == .stopped(.io(message: "disk")) }
        #expect(try await Self.wait(clock, after: 0) == .seconds(5))
        clock.advance(by: .seconds(5))
        #expect(try await Self.wait(clock, after: 1) == .seconds(10))
        #expect(updates.connection == .stopped(.io(message: "disk")))

        core.state.withLock { $0.watchRefused = nil }
        let before = updates.all.count
        clock.advance(by: .seconds(10))
        try await eventually("watching again") { updates.connection == .local && core.places.count == 2 }
        try await eventually("asked to read everything") {
            updates.all[before...].contains { $0.reread == .everything }
        }
        #expect(copy.feed.count == 1)
        await copy.close()
    }

    @Test func aReaderIsAskedToReadEverythingAfterAKeyChange() async throws {
        let core = FakeCore.reader()
        let next = FakeCore.reader()
        let copy = WorkingCopy(holder: CoreHolder(core, reopen: { _ in next }), hasServer: true)
        let updates = Updates(copy.updates())
        try await eventually("watching the writer's saves") { updates.connection == .local && core.places.count == 1 }
        let before = updates.all.count

        try await bounded("use") { try await copy.use(.stub("new-key")) }

        try await eventually("asked to read everything") {
            updates.all[before...].contains { $0.reread == .everything }
        }
        await copy.close()
    }

    @Test func aRefillThatFailsForNowShowsTheCopyOfflineUntilItSucceeds() async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let copy = Self.copy(core, clock)
        let updates = Updates(copy.updates())
        try await eventually("following") { updates.connection == .following }

        core.state.withLock {
            $0.hydration = .stale
            $0.slice = (["core.note"], .library, [])
            $0.hydrationCompletes = true
            $0.hydrateFails = .Network(message: "offline")
            $0.hydrateFailsFirst = 1
        }
        await core.change(0, .watchFailed(reason: ARefill.agedOut, cursor: "3"))
        try await eventually("offline") { updates.connection == .offline(.network(message: "offline")) }
        #expect(updates.all.contains { $0.connection == .connecting })
        try await ARefill.letWaitsPass(on: clock, until: updates.connection == .following)
        #expect(core.state.withLock { $0.hydrations.count } == 2)
        await copy.close()
    }

    @Test func catchUpsThatSucceedAtOnceAfterAFaultTakeOneStreamThatTheLastConsumerLetsGo() async throws {
        for round in 0..<60 {
            let core = FakeCore.writer()
            let copy = Self.copy(core, ManualClock())
            let updates = Updates(copy.updates())
            try await eventually("following") { updates.connection == .following }
            await core.fail(0, with: .Io(message: "disk"))
            try await eventually("the stream was let go") { copy.feed.count == 0 }

            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<8 { group.addTask { _ = try? await copy.catchUp() } }
            }
            try await eventually("one stream is held", within: 5) { copy.feed.count == 1 }
            // The stop may be heard first, showing the copy offline; the updates show a later success only once
            // read, and with the clock held, nothing but these catch-ups can show it following again.
            try await eventually("round \(round): following", within: 5) { updates.connection == .following }

            updates.cancel()
            try await eventually("round \(round): the last consumer let the stream go", within: 5) {
                copy.feed.count == 0
            }
            await copy.close()
        }
    }

    @Test func aSecondActivationNeverTellsThePreviousRunsConnection() async throws {
        let core = FakeCore.writer()
        let copy = Self.copy(core, ManualClock())
        let first = Updates(copy.updates())
        try await eventually("following") { first.connection == .following }
        first.cancel()
        try await eventually("the follow was let go") { copy.feed.count == 0 }

        let reached = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        copy.lifecycle.started.withLock {
            $0 = {
                reached.withLock { $0 = true }
                release.wait()
            }
        }
        let starting = Mutex<CopyUpdates?>(nil)
        DispatchQueue.global().async { starting.withLock { $0 = copy.updates() } }
        try await eventually("the run was held before its first step") { reached.withLock { $0 } }
        copy.lifecycle.started.withLock { $0 = nil }

        var joined = copy.updates().makeAsyncIterator()
        let told = await joined.next()?.connection
        release.signal()
        #expect(told == .connecting)
        try await eventually("the starting consumer was handed its updates") { starting.withLock { $0 } != nil }
        await copy.close()
    }

    // MARK: Ending

    @Test func aCloseWhileWaitingToAskAgainEndsTheWaitAndTheSequence() async throws {
        let core = FakeCore.writer()
        core.state.withLock { $0.catchUpFails = Self.offline }
        let clock = ManualClock()
        let copy = Self.copy(core, clock)
        let updates = Updates(copy.updates())
        _ = try await Self.wait(clock, after: 0)

        await copy.close()
        try await eventually("the sequence ended") { updates.ended }
        #expect(updates.connection == .closed)
        try await eventually("the wait ended") { clock.waiting == 0 }
        clock.advance(by: .seconds(300))
        #expect(Self.catchUps(core) == 1)

        let late = Updates(copy.updates())
        try await eventually("a sequence asked for after the close ended") { late.ended }
        #expect(late.all.map(\.connection) == [.closed])
    }

    @Test func aCanceledConsumerLetsTheFollowAndItsWaitGo() async throws {
        let core = FakeCore.writer()
        core.state.withLock { $0.catchUpFails = Self.offline }
        let clock = ManualClock()
        let copy = Self.copy(core, clock)
        let updates = Updates(copy.updates())
        _ = try await Self.wait(clock, after: 0)

        updates.cancel()
        try await eventually("the follow was let go") { copy.feed.count == 0 && clock.waiting == 0 }
        try await eventually("the place was stopped") { core.places.first?.stopped == true }
        clock.advance(by: .seconds(300))
        #expect(Self.catchUps(core) == 1)

        let again = Updates(copy.updates())
        try await eventually("a new consumer starts again") { Self.catchUps(core) == 2 }
        _ = again
        await copy.close()
    }

    // MARK: Coalescing

    @Test func aBurstOfEventsWhileTheAppReadsArrivesAsOneUpdateNamingEachRowOnce() async throws {
        let core = FakeCore.writer()
        let copy = Self.copy(core, ManualClock())
        var updates = copy.updates().makeAsyncIterator()
        var update = await updates.next()
        #expect(update?.reread == .everything)
        while update?.connection != .following { update = await updates.next() }

        for n in 0..<10_000 { await core.change(0, Self.applied("i\(n % 50)", n)) }
        let burst = try #require(await updates.next())
        guard case .parts(let parts) = burst.reread else {
            Issue.record("the burst asked to read everything: \(burst.reread)")
            return
        }
        #expect(Set(parts.rows.items) == Set((0..<50).map { "i\($0)" }))
        #expect(parts.rows.items.count == 50)

        await core.change(0, Self.applied("j", 10_000))
        let next = try #require(await updates.next())
        #expect(next.reread == .parts(Reread.Parts(rows: ChangedRows(items: ["j"]))))
        await copy.close()
    }

    @Test func aBurstNamingMoreRowsThanTheLimitAsksToReadEverything() async throws {
        let core = FakeCore.writer()
        let copy = Self.copy(core, ManualClock())
        var updates = copy.updates().makeAsyncIterator()
        var update = await updates.next()
        while update?.connection != .following { update = await updates.next() }

        for n in 0..<10_000 { await core.change(0, Self.applied("i\(n)", n)) }
        #expect(await updates.next()?.reread == .everything)
        await copy.close()
    }

    static func resting(_ clock: ManualClock) async throws -> (FakeCore, WorkingCopy, [Updates]) {
        let core = FakeCore.writer()
        let copy = WorkingCopy(holder: CoreHolder(core), hasServer: false, refillClock: .init(clock))
        let followers = [Updates(copy.updates()), Updates(copy.updates())]
        try await eventually("the first updates") { followers.allSatisfy { $0.all.count == 1 } }
        return (core, copy, followers)
    }

    static func change(_ item: String, _ core: FakeCore, _ copy: WorkingCopy) {
        core.state.withLock { $0.changedItems.append(item) }
        copy.announce(Marfa.Change(origin: .refreshed(.trashed), itemId: nil, edgeId: nil))
    }

    @Test func aRunOfChangesIsToldAsOneUpdateOnceEachFollowersOwnRestEnds() async throws {
        let clock = ManualClock()
        let (core, copy, early) = try await Self.resting(clock)
        clock.advance(by: .milliseconds(60))
        let late = Updates(copy.updates())
        try await eventually("the late follower's first update") { late.all.count == 1 }

        for n in 0..<300 { Self.change("i\(n)", core, copy) }
        try await eventually("every follower rests") { clock.waiting == 3 }
        clock.advance(by: .milliseconds(40))
        try await eventually("the early followers heard the run") { early.allSatisfy { $0.all.count == 2 } }
        #expect(late.all.count == 1)
        clock.advance(by: .milliseconds(60))
        try await eventually("the late follower heard the run") { late.all.count == 2 }

        for follower in early + [late] {
            #expect(follower.namedItems.count == 300)
            #expect(Set(follower.namedItems) == Set((0..<300).map { "i\($0)" }))
        }
        await copy.close()
    }

    @Test func aChangeAfterAQuietSpellIsToldWithNoWait() async throws {
        let clock = ManualClock()
        let (core, copy, followers) = try await Self.resting(clock)
        clock.advance(by: .milliseconds(100))

        Self.change("a", core, copy)
        try await eventually("the change was told") { followers.allSatisfy { $0.namedItems == ["a"] } }
        #expect(clock.requested.isEmpty)
        await copy.close()
    }

    @Test func aCancelAndACloseEndASequenceThatRests() async throws {
        let clock = ManualClock()
        let (core, copy, followers) = try await Self.resting(clock)
        Self.change("a", core, copy)
        try await eventually("both rest") { clock.waiting == 2 }

        followers[0].cancel()
        try await eventually("the canceled one ended") { followers[0].ended && clock.waiting == 1 }
        #expect(!followers[1].ended)
        await copy.close()
        try await eventually("the other ended") { followers[1].ended }
        #expect(followers.map { $0.all.map(\.connection) } == [[.local], [.local, .closed]])
        try await eventually("no rest is left") { clock.waiting == 0 }
    }

    @Test func eachChangeAsksForThePartItChanged() async throws {
        let core = FakeCore.writer()
        let copy = Self.copy(core, ManualClock())
        var updates = copy.updates().makeAsyncIterator()
        var update = await updates.next()
        while update?.connection != .following { update = await updates.next() }

        let told: [(Marfa.Change.Origin, Reread)] = [
            (.refreshed(.viewWritten), .parts(Reread.Parts(views: true))),
            (.refreshed(.catalog), .parts(Reread.Parts(catalog: true))),
            (.refreshed(.forgotten), .parts(Reread.Parts(queue: true))),
            (.local(.createItem), .parts(Reread.Parts(queue: true))),
            (.saved(dataVersion: 2), .everything),
        ]
        for (origin, reread) in told {
            copy.announce(Marfa.Change(origin: origin, itemId: nil, edgeId: nil))
            #expect(await updates.next()?.reread == reread, "\(origin)")
        }
        await copy.close()
    }

    // MARK: Progress

    @Test func aRunningHydrationTellsItsProgressAndAsksToReadTheRowsThatArrived() async throws {
        let core = FakeCore.writer()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        core.state.withLock {
            $0.hydrateGate = gate
            $0.itemsExpected = 10
            $0.itemsListed = 2
        }
        let clock = ManualClock()
        let copy = Self.copy(core, clock)
        let updates = Updates(copy.updates())
        try await eventually("following") { updates.connection == .following }

        let hydrating = Task { try await copy.hydrate(types: ["app.test.entry"], tier: .all) }
        try await eventually("the progress is told") { updates.all.last?.fill == FillProgress(listed: 2, expected: 10) }
        #expect(updates.all.last?.fill?.fraction == 0.2)
        let before = updates.all.count
        core.state.withLock { $0.itemsListed = 6 }
        try await eventually("the next reading waits") { clock.waiting > 0 }
        clock.advance(by: .milliseconds(500))
        try await eventually("the new progress is told") {
            updates.all.last?.fill == FillProgress(listed: 6, expected: 10)
        }
        #expect(updates.all[before...].contains { $0.reread == .everything })

        gate.signal()
        _ = try await hydrating.value
        try await eventually("the progress is cleared") { updates.all.last?.fill == nil }
        await copy.close()
    }

    @Test func aHydrationIsToldToReadEverythingOnceWhenNoRowArrivedWhileItRan() async throws {
        let core = FakeCore.writer()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        core.state.withLock {
            $0.hydrateGate = gate
            $0.itemsExpected = 10
        }
        let clock = ManualClock()
        let copy = Self.copy(core, clock)
        let updates = Updates(copy.updates())
        try await eventually("following") { updates.connection == .following }
        let before = updates.all.count

        let hydrating = Task { try await copy.hydrate(types: ["app.test.entry"], tier: .all) }
        try await eventually("the progress is told") { updates.all.last?.fill == FillProgress(listed: 0, expected: 10) }
        gate.signal()
        _ = try await hydrating.value
        try await eventually("the progress is cleared") { updates.all.last?.fill == nil }
        try await eventually("the hydration is told") { updates.all[before...].contains { $0.reread == .everything } }
        #expect(updates.all[before...].filter { $0.reread == .everything }.count == 1)
        #expect(updates.all.last?.reread == .everything)
        await copy.close()
    }
}
