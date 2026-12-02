import Foundation
import MarfaCore
import Synchronization
import Testing

@testable import Marfa

/// What the connection says when the app's own catch-up or hydration fails.
@Suite(.timeLimit(.minutes(1)))
struct AnAppCallThatFails {
    typealias Fault = (core: MarfaCore.MarfaError, error: Marfa.MarfaError)

    /// Faults that prove something of the server or the copy, and are not transient or a key refusal.
    static let faults: [Fault] = [
        (.Store(message: "damaged"), .store(message: "damaged")),
        (.Decoding(message: "garbled"), .decoding(message: "garbled")),
        (.NoCatalog(message: "none"), .noCatalog(message: "none")),
        (
            .Server(status: 400, code: "bad_request", message: "no", details: nil, server: nil),
            .server(status: 400, code: "bad_request", message: "no", details: nil, server: nil)
        ),
        (
            .WrongServer(expected: "a", got: "b", message: "m"),
            .wrongServer(expected: "a", got: "b", message: "m")
        ),
    ]

    private func followingCopy(_ core: FakeCore, _ clock: ManualClock) async throws -> (WorkingCopy, Updates) {
        let copy = ALifecycle.copy(core, clock)
        let updates = Updates(copy.updates())
        try await eventually("following") { updates.connection == .following }
        return (copy, updates)
    }

    @Test(arguments: faults)
    func stopsAFollowingCopyUntilACatchUpSucceeds(fault: Fault) async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let (copy, updates) = try await followingCopy(core, clock)

        core.state.withLock { $0.catchUpFails = fault.core }
        await #expect(throws: fault.error) { try await copy.catchUp() }
        try await eventually("stopped") { updates.connection == .stopped(fault.error) }
        #expect(try await ALifecycle.wait(clock, after: 0) == .seconds(300))

        // A server event does not show the copy following: only a catch-up that succeeds does.
        await core.change(0, ALifecycle.applied("a"))
        try await eventually("the event's row was named") { updates.namedItems.contains("a") }
        #expect(updates.connection == .stopped(fault.error))

        core.state.withLock { $0.catchUpFails = nil }
        clock.advance(by: .seconds(300))
        try await eventually("following once the slow retry succeeded") { updates.connection == .following }
        await copy.close()
    }

    @Test func stoppedByAnAppCallFollowsAgainWhenTheAppsOwnCatchUpSucceeds() async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let (copy, updates) = try await followingCopy(core, clock)

        core.state.withLock { $0.catchUpFails = .Store(message: "damaged") }
        await #expect(throws: Marfa.MarfaError.store(message: "damaged")) { try await copy.catchUp() }
        try await eventually("stopped") { updates.connection == .stopped(.store(message: "damaged")) }

        core.state.withLock { $0.catchUpFails = nil }
        _ = try await copy.catchUp()
        try await eventually("following") { updates.connection == .following }
        try await eventually("the slow retry was dropped") { clock.waiting == 0 }
        await copy.close()
    }

    @Test func stopsAFollowingCopyWhenTheAppsHydrationFails() async throws {
        let core = FakeCore.writer()
        let (copy, updates) = try await followingCopy(core, ManualClock())

        core.state.withLock { $0.hydrateFails = .Decoding(message: "garbled") }
        await #expect(throws: Marfa.MarfaError.decoding(message: "garbled")) {
            try await copy.hydrate(types: ["app.test.entry"], tier: .all)
        }
        try await eventually("stopped") { updates.connection == .stopped(.decoding(message: "garbled")) }
        await copy.close()
    }

    @Test(arguments: faults)
    func tellsACopyWithoutAHydrationWhyItNeedsOne(fault: Fault) async throws {
        let core = FakeCore.writer()
        core.state.withLock {
            $0.hydration = .never
            $0.hydrationCompletes = true
        }
        let clock = ManualClock()
        let copy = ALifecycle.copy(core, clock)
        let updates = Updates(copy.updates())
        try await eventually("waiting for a hydration") { updates.connection == .needsHydration(nil) }

        core.state.withLock { $0.hydrateFails = fault.core }
        await #expect(throws: fault.error) { try await copy.hydrate(types: ["app.test.entry"], tier: .all) }
        try await eventually("needs a hydration, and why") { updates.connection == .needsHydration(fault.error) }
        #expect(clock.waiting == 0, "a copy that needs a hydration was asked again")
        #expect(ALifecycle.catchUps(core) == 0)

        core.state.withLock { $0.hydrateFails = nil }
        _ = try await copy.hydrate(types: ["app.test.entry"], tier: .all)
        try await eventually("following") { updates.connection == .following }
        await copy.close()
    }

    @Test func aServerThatAnswersAsAnotherOneShowsAsAConnectionOnTheFirstCall() async throws {
        let wrong = Marfa.MarfaError.wrongServer(expected: "a", got: "b", message: "m")
        // A copy that holds a hydration is caught up as updates begin.
        let hydrated = FakeCore.writer()
        hydrated.state.withLock { $0.catchUpFails = .WrongServer(expected: "a", got: "b", message: "m") }
        let copy = ALifecycle.copy(hydrated, ManualClock())
        let updates = Updates(copy.updates())
        try await eventually("stopped") { updates.connection == .stopped(wrong) }
        await copy.close()
    }

    @Test(arguments: [
        MarfaCore.MarfaError.Canceled(message: "canceled")
    ])
    func changesNothingWhenTheCallEndsWithoutProvingAnything(fault: MarfaCore.MarfaError) async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let (copy, updates) = try await followingCopy(core, clock)
        let before = updates.all.count

        core.state.withLock { $0.catchUpFails = fault }
        await #expect(throws: (any Error).self) { try await copy.catchUp() }
        #expect(copy.lifecycle.connection == .following)
        try await Task.sleep(for: .milliseconds(100))
        #expect(updates.all.count == before)
        #expect(clock.waiting == 0)
        await copy.close()
    }

    @Test(arguments: [
        Marfa.MarfaError.keyChanging(message: "m"), .canceled(message: "m"), .closed(message: "m"),
        .invalid(message: "m"), .unknownType(message: "m", server: nil),
        .validation(code: "validation_error", message: "m", details: nil, server: nil),
    ])
    func changesNothingForAnErrorThatProvesNothingOfTheServerOrTheCopy(error: Marfa.MarfaError) async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let (copy, updates) = try await followingCopy(core, clock)

        copy.lifecycle.failed(error)
        #expect(copy.lifecycle.connection == .following)
        try await Task.sleep(for: .milliseconds(100))
        #expect(updates.connection == .following)
        #expect(clock.waiting == 0)
        await copy.close()
    }

    @Test func leavesARefusedKeyAlone() async throws {
        let core = FakeCore.writer()
        let (copy, updates) = try await followingCopy(core, ManualClock())
        let refusal = Marfa.MarfaError.unauthorized(code: "unauthorized", message: "no", server: nil)
        await core.change(
            0,
            .watchFailed(
                reason: .Unauthorized(code: "unauthorized", message: "no", server: nil),
                cursor: "3"))
        try await eventually("key refused") { updates.connection == .keyRefused(refusal) }

        copy.lifecycle.failed(Marfa.MarfaError.store(message: "damaged"))
        #expect(copy.lifecycle.connection == .keyRefused(refusal))
        await copy.close()
    }

    // MARK: A transient failure of an app's call

    @Test func aTransientFailureOfAnAppCallLeavesAStoppedCopyStopped() async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let (copy, updates) = try await followingCopy(core, clock)
        let stopped = Marfa.MarfaError.store(message: "damaged")

        core.state.withLock { $0.catchUpFails = .Store(message: "damaged") }
        await #expect(throws: stopped) { try await copy.catchUp() }
        try await eventually("stopped") { updates.connection == .stopped(stopped) }

        core.state.withLock { $0.catchUpFails = ALifecycle.offline }
        await #expect(throws: (any Error).self) { try await copy.catchUp() }
        await core.change(0, ALifecycle.applied("a"))
        try await eventually("the event's row was named") { updates.namedItems.contains("a") }
        #expect(updates.connection == .stopped(stopped))
        #expect(copy.lifecycle.connection == .stopped(stopped))
        await copy.close()
    }

    // MARK: A transient failure of an app's call on a copy that needs a hydration

    private static func isOffline(_ connection: CopyConnection?) -> Bool {
        if case .offline? = connection { true } else { false }
    }

    /// The `count`th wait of a retry, which a hydration's half-second progress reads sit between.
    private static func retryWait(_ clock: ManualClock, _ count: Int) async throws -> Duration {
        try await eventually("a retry was waited for") {
            clock.requested.filter { $0 >= .seconds(1) }.count > count && clock.waiting > 0
        }
        return clock.requested.filter { $0 >= .seconds(1) }[count]
    }

    private func copyWithoutAHydration(_ core: FakeCore, _ clock: ManualClock) async throws -> (WorkingCopy, Updates) {
        core.state.withLock {
            $0.hydration = .never
            $0.hydrationCompletes = true
        }
        let copy = ALifecycle.copy(core, clock)
        let updates = Updates(copy.updates())
        try await eventually("waiting for a hydration") { updates.connection == .needsHydration(nil) }
        return (copy, updates)
    }

    @Test func aFirstHydrationThatFailsOnTheNetworkIsOfflineThenAsksForAHydrationAgain() async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let (copy, updates) = try await copyWithoutAHydration(core, clock)
        let network = Marfa.MarfaError.network(message: "offline")

        core.state.withLock { $0.hydrateFails = ALifecycle.offline }
        await #expect(throws: network) { try await copy.hydrate(types: ["app.test.entry"], tier: .all) }
        try await eventually("offline") { updates.connection == .offline(network) }
        #expect(try await Self.retryWait(clock, 0) == .seconds(5))

        // A server event does not show the copy following: only a hydration or a catch-up that succeeds does.
        await core.change(0, ALifecycle.applied("a"))
        try await eventually("the event's row was named") { updates.namedItems.contains("a") }
        #expect(updates.connection == .offline(network))

        clock.advance(by: .seconds(5))
        try await eventually("asks for a hydration again") { updates.connection == .needsHydration(nil) }
        #expect(ALifecycle.catchUps(core) == 0, "a copy without a hydration was caught up")
        #expect(clock.waiting == 0)

        core.state.withLock { $0.hydrateFails = nil }
        _ = try await copy.hydrate(types: ["app.test.entry"], tier: .all)
        try await eventually("following") { updates.connection == .following }
        await copy.close()
    }

    @Test func aFirstHydrationThatKeepsFailingOnTheNetworkWaitsLongerEachTime() async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let (copy, updates) = try await copyWithoutAHydration(core, clock)
        let network = Marfa.MarfaError.network(message: "offline")
        core.state.withLock { $0.hydrateFails = ALifecycle.offline }

        for (round, wait) in [5, 10, 20].enumerated() {
            await #expect(throws: network) { try await copy.hydrate(types: ["app.test.entry"], tier: .all) }
            try await eventually("offline") { updates.connection == .offline(network) }
            #expect(try await Self.retryWait(clock, round) == .seconds(wait))
            clock.advance(by: .seconds(wait))
            try await eventually("asks for a hydration again") { updates.connection == .needsHydration(nil) }
        }
        await copy.close()
    }

    @Test func aFaultWhileOfflineBeforeAHydrationStillAsksForTheHydration() async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let (copy, updates) = try await copyWithoutAHydration(core, clock)
        let network = Marfa.MarfaError.network(message: "offline")
        let garbled = Marfa.MarfaError.decoding(message: "garbled")

        core.state.withLock { $0.hydrateFails = ALifecycle.offline }
        await #expect(throws: network) { try await copy.hydrate(types: ["app.test.entry"], tier: .all) }
        try await eventually("offline") { updates.connection == .offline(network) }

        core.state.withLock { $0.hydrateFails = .Decoding(message: "garbled") }
        await #expect(throws: garbled) { try await copy.hydrate(types: ["app.test.entry"], tier: .all) }
        try await eventually("needs the hydration, for the fault") { updates.connection == .needsHydration(garbled) }
        #expect(ALifecycle.catchUps(core) == 0, "a copy without a hydration was caught up")
        await copy.close()
    }

    @Test func aFirstHydrationThatIsRateLimitedWaitsAsLongAsTheServerAsks() async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let (copy, updates) = try await copyWithoutAHydration(core, clock)

        core.state.withLock {
            $0.hydrateFails = .RateLimited(
                code: "rate_limited", message: "slow down", retryAfterSeconds: 60,
                server: nil)
        }
        await #expect(throws: (any Error).self) { try await copy.hydrate(types: ["app.test.entry"], tier: .all) }
        try await eventually("offline") { Self.isOffline(updates.connection) }
        #expect(try await Self.retryWait(clock, 0) == .seconds(60))

        clock.advance(by: .seconds(5))
        try await Task.sleep(for: .milliseconds(100))
        #expect(Self.isOffline(updates.connection), "asked again before the rate limit allowed")

        clock.advance(by: .seconds(55))
        try await eventually("asks for a hydration again") { updates.connection == .needsHydration(nil) }
        await copy.close()
    }

    @Test func anExpiredCopyThatFailsToHydrateOnTheNetworkIsOfflineThenNeedsItsHydrationAgain() async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let expired = Marfa.MarfaError.copyExpired(reason: "catchup_too_old", message: "refill", server: nil)
        core.state.withLock {
            $0.catchUpFails = .CopyExpired(
                reason: "catchup_too_old", message: "refill",
                server: nil)
        }
        let copy = ALifecycle.copy(core, clock)
        let updates = Updates(copy.updates())
        try await eventually("needs a hydration, and why") { updates.connection == .needsHydration(expired) }

        core.state.withLock { $0.hydrateFails = ALifecycle.offline }
        await #expect(throws: (any Error).self) { try await copy.hydrate(types: ["app.test.entry"], tier: .all) }
        try await eventually("offline") { updates.connection == .offline(.network(message: "offline")) }
        await core.change(0, ALifecycle.applied("a"))
        try await eventually("the event's row was named") { updates.namedItems.contains("a") }
        #expect(Self.isOffline(updates.connection))

        let catchUps = ALifecycle.catchUps(core)
        clock.advance(by: .seconds(5))
        try await eventually("needs its hydration again, and why") { updates.connection == .needsHydration(expired) }
        #expect(ALifecycle.catchUps(core) == catchUps, "an expired copy was caught up")

        core.state.withLock {
            $0.hydrateFails = nil
            $0.catchUpFails = nil
        }
        _ = try await copy.hydrate(types: ["app.test.entry"], tier: .all)
        try await eventually("following") { updates.connection == .following }
        await copy.close()
    }

    @Test func aTransientFailureOfAnAppCatchUpOnACopyWithoutAHydrationIsOfflineToo() async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let (copy, updates) = try await copyWithoutAHydration(core, clock)

        core.state.withLock { $0.catchUpFails = ALifecycle.offline }
        await #expect(throws: (any Error).self) { try await copy.catchUp() }
        try await eventually("offline") { Self.isOffline(updates.connection) }
        clock.advance(by: .seconds(5))
        try await eventually("asks for a hydration again") { updates.connection == .needsHydration(nil) }
        #expect(ALifecycle.catchUps(core) == 1, "only the app's own catch-up was made")
        await copy.close()
    }

    // MARK: Before the first status read lands

    @Test func aHydrationThatFailedBeforeTheFirstStatusReadLandedKeepsItsErrorAndDropsTheRetry() async throws {
        let core = FakeCore.writer()
        let status = DispatchSemaphore(value: 0)
        defer { status.signal() }
        core.state.withLock {
            $0.hydration = .never
            $0.statusGate = status
            $0.hydrateFails = .WrongServer(expected: "a", got: "b", message: "m")
        }
        let clock = ManualClock()
        let copy = ALifecycle.copy(core, clock)
        let updates = Updates(copy.updates())
        try await eventually("the first status read began") { core.state.withLock { $0.statusGate == nil } }

        let wrong = Marfa.MarfaError.wrongServer(expected: "a", got: "b", message: "m")
        await #expect(throws: wrong) { try await copy.hydrate(types: ["app.test.entry"], tier: .all) }
        try await eventually("stopped by the call") { updates.connection == .stopped(wrong) }
        try await eventually("the slow retry was asked for") { clock.requested.contains(.seconds(300)) }

        status.signal()
        try await eventually("needs a hydration, and why") { updates.connection == .needsHydration(wrong) }
        try await eventually("the slow retry was dropped") { clock.waiting == 0 }
        #expect(ALifecycle.catchUps(core) == 0)
        await copy.close()
    }

    @Test func aHydrationThatCompletedBeforeTheFirstStatusReadLandedStaysFollowing() async throws {
        let core = FakeCore.writer()
        let status = DispatchSemaphore(value: 0)
        defer { status.signal() }
        core.state.withLock {
            $0.hydration = .inProgress
            $0.hydrationCompletes = true
            $0.statusGate = status
        }
        let copy = ALifecycle.copy(core, ManualClock())
        let updates = Updates(copy.updates())
        try await eventually("the first status read began") { core.state.withLock { $0.statusGate == nil } }

        _ = try await copy.hydrate(types: ["app.test.entry"], tier: .all)
        try await eventually("following") { updates.connection == .following }

        status.signal()
        try await eventually("the held status read returned") { core.state.withLock { $0.heldStatuses == 1 } }
        copy.lifecycle.whileLocked {}
        #expect(copy.lifecycle.connection == .following)
        await copy.close()
    }

    @Test func aStatusReadTakenBeforeAHydrationAndAStopDoesNotStrandTheCopy() async throws {
        let core = FakeCore.writer()
        let status = DispatchSemaphore(value: 0)
        defer { status.signal() }
        core.state.withLock {
            $0.hydration = .never
            $0.hydrationCompletes = true
            $0.statusGate = status
        }
        let clock = ManualClock()
        let copy = ALifecycle.copy(core, clock)
        let updates = Updates(copy.updates())
        try await eventually("the first status read began") { core.state.withLock { $0.statusGate == nil } }

        _ = try await copy.hydrate(types: ["app.test.entry"], tier: .all)
        try await eventually("following") { updates.connection == .following }
        let stopped = Marfa.MarfaError.store(message: "damaged")
        core.state.withLock { $0.catchUpFails = .Store(message: "damaged") }
        await #expect(throws: stopped) { try await copy.catchUp() }
        try await eventually("stopped") { updates.connection == .stopped(stopped) }

        status.signal()
        try await eventually("the held status read returned") { core.state.withLock { $0.heldStatuses == 1 } }
        copy.lifecycle.whileLocked {}
        #expect(copy.lifecycle.connection == .stopped(stopped))
        #expect(clock.waiting == 1, "the slow retry was dropped")
        await copy.close()
    }

    // MARK: Calls that began before a key change

    @Test(arguments: [
        MarfaCore.MarfaError.Store(message: "old core"),
        .Unauthorized(code: "unauthorized", message: "old key", server: nil),
    ])
    func aCallThatBeganBeforeAKeyChangeSaysNothingOfTheNewKeysCopy(fault: MarfaCore.MarfaError) async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let (copy, updates) = try await followingCopy(core, clock)
        let app = DispatchSemaphore(value: 0)
        defer { app.signal() }
        let pull = DispatchSemaphore(value: 0)
        defer { pull.signal() }
        core.state.withLock { $0.catchUpScript = [(app, fault), (pull, nil)] }

        let calling = Task { try await copy.catchUp() }
        try await eventually("the call is in the core") { core.state.withLock { $0.catchUpScript.count == 1 } }
        copy.lifecycle.keyWillChange()
        copy.lifecycle.keyReplaced()
        copy.lifecycle.keyChanged()
        app.signal()
        await #expect(throws: (any Error).self) { try await calling.value }

        try await eventually("the new key's catch-up is in the core") {
            core.state.withLock { $0.catchUpScript.isEmpty }
        }
        #expect(copy.lifecycle.connection == .connecting)
        #expect(clock.waiting == 0)
        pull.signal()
        try await eventually("following") { updates.connection == .following }
        await copy.close()
    }

    // MARK: A stopped copy's own retry

    @Test func aStoppedCopyStaysStoppedWhenItsOwnRetryFailsOnTheNetwork() async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let (copy, updates) = try await followingCopy(core, clock)
        let stopped = Marfa.MarfaError.store(message: "damaged")

        core.state.withLock { $0.catchUpFails = .Store(message: "damaged") }
        await #expect(throws: stopped) { try await copy.catchUp() }
        try await eventually("stopped") { updates.connection == .stopped(stopped) }
        #expect(try await ALifecycle.wait(clock, after: 0) == .seconds(300))

        let before = ALifecycle.catchUps(core)
        core.state.withLock { $0.catchUpFails = ALifecycle.offline }
        clock.advance(by: .seconds(300))
        try await eventually("the retry ran") { ALifecycle.catchUps(core) == before + 1 }
        #expect(try await ALifecycle.wait(clock, after: 1) == .seconds(300), "the retry was not asked for again")

        await core.change(0, ALifecycle.applied("a"))
        try await eventually("the event's row was named") { updates.namedItems.contains("a") }
        #expect(copy.lifecycle.connection == .stopped(stopped))
        #expect(updates.connection == .stopped(stopped))

        core.state.withLock { $0.catchUpFails = nil }
        clock.advance(by: .seconds(300))
        try await eventually("following once a retry succeeded") { updates.connection == .following }
        await copy.close()
    }

    @Test func aNewRunForgetsTheStopOfTheRunBefore() async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let (copy, updates) = try await followingCopy(core, clock)
        let stopped = Marfa.MarfaError.store(message: "damaged")

        core.state.withLock { $0.catchUpFails = .Store(message: "damaged") }
        await #expect(throws: stopped) { try await copy.catchUp() }
        try await eventually("stopped") { updates.connection == .stopped(stopped) }
        updates.cancel()
        try await eventually("the follow was let go") { copy.feed.count == 0 && clock.waiting == 0 }

        // The new run's first catch-up fails on the network: it is offline and asks again, not stuck connecting.
        core.state.withLock { $0.catchUpFails = ALifecycle.offline }
        let again = Updates(copy.updates())
        try await eventually("offline") {
            if case .offline = again.connection { return true }
            return false
        }
        #expect(try await ALifecycle.wait(clock, after: 1) > .zero, "the offline catch-up was not asked again")
        again.cancel()
        await copy.close()
    }

    // MARK: A call that starts during a key change

    @Test func aCallThatBeganDuringAKeyChangeSaysNothingOfTheNewKeysCopy() async throws {
        let core = FakeCore.writer()
        let clock = ManualClock()
        let (copy, updates) = try await followingCopy(core, clock)
        let app = DispatchSemaphore(value: 0)
        defer { app.signal() }
        let pull = DispatchSemaphore(value: 0)
        defer { pull.signal() }
        core.state.withLock { $0.catchUpScript = [(app, .Store(message: "old core")), (pull, nil)] }

        copy.lifecycle.keyWillChange()
        let calling = Task { try await copy.catchUp() }
        try await eventually("the call is in the core") { core.state.withLock { $0.catchUpScript.count == 1 } }
        copy.lifecycle.keyReplaced()
        copy.lifecycle.keyChanged()
        app.signal()
        await #expect(throws: (any Error).self) { try await calling.value }

        try await eventually("the new key's catch-up is in the core") {
            core.state.withLock { $0.catchUpScript.isEmpty }
        }
        #expect(copy.lifecycle.connection == .connecting)
        #expect(clock.waiting == 0)
        pull.signal()
        try await eventually("following") { updates.connection == .following }
        await copy.close()
    }

    // MARK: Order

    @Test func aCallDoesNotRunBeforeTheCallBeforeItHasReported() async throws {
        let core = FakeCore.writer()
        let (copy, updates) = try await followingCopy(core, ManualClock())
        let lifecycle = copy.lifecycle
        let first = DispatchSemaphore(value: 0)
        defer { first.signal() }
        core.state.withLock { $0.catchUpScript = [(first, nil), (nil, .Store(message: "second"))] }
        let a = Task { try await copy.catchUp() }
        try await eventually("the first is in the core") { core.state.withLock { $0.catchUpScript.count == 1 } }
        let b = Task { try await copy.catchUp() }
        try await Task.sleep(for: .milliseconds(20))
        let before = ALifecycle.catchUps(core)

        // While the lifecycle is busy, the first call ends: the second must still wait for it to report. The
        // holder runs on its own thread and lets go by the clock, and looks at the core from inside the lock, so
        // nothing here waits for a task to get a turn: the first call's report blocks a cooperative thread
        // until the lock is free, and a pool with no free thread would otherwise never run the release.
        let held = Mutex(false)
        let seen = Mutex<Int?>(nil)
        let holder = Thread {
            lifecycle.whileLocked {
                held.withLock { $0 = true }
                Thread.sleep(forTimeInterval: 0.4)
                seen.withLock { $0 = ALifecycle.catchUps(core) }
            }
        }
        holder.start()
        try await eventually("the lock is held") { held.withLock { $0 } }
        first.signal()
        try await eventually("the lock was let go") { seen.withLock { $0 != nil } }
        #expect(seen.withLock { $0 } == before + 1, "the second call ran before the first had reported")

        _ = try await a.value
        await #expect(throws: (any Error).self) { try await b.value }
        #expect(copy.lifecycle.connection == .stopped(.store(message: "second")))
        // The stream delivers on its own task, so it can lag the lifecycle by a turn.
        try await eventually("the stream says stopped") { updates.connection == .stopped(.store(message: "second")) }
        await copy.close()
    }
}
