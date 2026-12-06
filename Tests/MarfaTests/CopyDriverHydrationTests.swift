import Foundation
import MarfaCore
import Synchronization
import Testing

@testable import Marfa

@Suite(.timeLimit(.minutes(1)))
struct ACopyDriverHydrating {
    static let hydration = CopyHydration(types: ["app.test.entry"], tier: .all, edgeTypes: ["app.test.link"])
    static let offline = MarfaCore.MarfaError.Network(message: "offline")

    final class Rig: Sendable {
        let core: FakeCore
        let copyClock: ManualClock
        let clock: ManualClock
        let copy: WorkingCopy
        let driver: CopyDriver
        let paths: Paths
        let passed = Mutex(0)

        init(
            core: FakeCore, copyClock: ManualClock, clock: ManualClock, copy: WorkingCopy, driver: CopyDriver,
            paths: Paths
        ) {
            self.core = core
            self.copyClock = copyClock
            self.clock = clock
            self.copy = copy
            self.driver = driver
            self.paths = paths
        }

        var hydrations: Int { core.state.withLock { $0.hydrations.count } }

        // The copy's own retry wait ends first and shows the copy needing hydration again; the driver's wait then ends.
        func passCopyWait() async throws {
            try await eventually("the copy waited to retry") {
                copyClock.waiting > 0
                    && copyClock.requested.dropFirst(passed.withLock { $0 }).contains { $0 >= .seconds(5) }
            }
            let wait = try #require(copyClock.requested.dropFirst(passed.withLock { $0 }).first { $0 >= .seconds(5) })
            passed.withLock { $0 = copyClock.requested.count }
            copyClock.advance(by: wait)
        }

        func nextWait() async throws -> Duration {
            try await eventually("a wait was asked for") { clock.waiting > 0 }
            return try #require(clock.requested.last)
        }
    }

    final class Paths: PathWatching {
        private let signal = Mutex<(@Sendable () -> Void)?>(nil)

        func start(_ satisfied: @escaping @Sendable () -> Void) -> PlatformWatch {
            signal.withLock { $0 = satisfied }
            return PlatformWatch {}
        }

        func satisfy() { signal.withLock { $0 }?() }
    }

    static func rig(
        _ core: FakeCore = .writer(), holder: CoreHolder? = nil, workspace: NotificationCenter? = nil
    ) -> Rig {
        let copyClock = ManualClock()
        let clock = ManualClock()
        let copy = WorkingCopy(holder: holder ?? CoreHolder(core), hasServer: true, refillClock: .init(copyClock))
        let paths = Paths()
        let driver = CopyDriver(
            copy: copy, hydrating: hydration, pace: ACopyDriver.pace, clock: .init(clock),
            platform: PlatformSignals(paths: paths, center: NotificationCenter(), workspace: workspace))
        return Rig(core: core, copyClock: copyClock, clock: clock, copy: copy, driver: driver, paths: paths)
    }

    static func needing() -> FakeCore {
        let core = FakeCore.writer()
        core.state.withLock {
            $0.hydration = .never
            $0.hydrationCompletes = true
        }
        return core
    }

    @Test func aCopyThatNeedsHydrationIsHydratedWithTheAppsTypesTierAndEdgeTypes() async throws {
        let rig = Self.rig(Self.needing())
        try await eventually("hydrated") { rig.hydrations == 1 }
        let options = try #require(rig.core.state.withLock { $0.hydrationOptions })
        #expect(options.types == ["app.test.entry"])
        #expect(options.tier == .all)
        #expect(options.edgeTypes == ["app.test.link"])
        try await rig.driver.close()
    }

    @Test func aCopyThatIsAlreadyHydratedIsNotHydratedAgain() async throws {
        let rig = Self.rig()
        try await eventually("following") { rig.core.state.withLock { $0.catchUps } == 1 }
        #expect(rig.hydrations == 0)
        try await rig.driver.close()
    }

    @Test func aFailedHydrationIsTriedAgainAfterFiveThenTenSecondsAndSoOn() async throws {
        let core = Self.needing()
        core.state.withLock { $0.hydrateFails = Self.offline }
        let rig = Self.rig(core)
        try await eventually("first try") { rig.hydrations == 1 }
        var waits: [Duration] = []
        for attempt in 0..<4 {
            try await rig.passCopyWait()
            let wait = try await rig.nextWait()
            waits.append(wait)
            rig.clock.advance(by: wait)
            try await eventually("tried again") { rig.hydrations == attempt + 2 }
        }
        #expect(waits == [5, 10, 20, 40].map { Duration.seconds($0) })
        try await rig.driver.close()
    }

    @Test func aFailureThatIsNotAMarfaErrorIsWaitedOutToo() async throws {
        struct Odd: Error {}
        let core = Self.needing()
        core.state.withLock { $0.hydrateThrows = Odd() }
        let rig = Self.rig(core)
        try await eventually("first try") { rig.hydrations == 1 }
        let wait = try await rig.nextWait()
        #expect(wait > .zero)
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.hydrations == 1, "tried again without waiting")
        try await rig.driver.close()
    }

    @Test func syncingNowOnACopyWaitingToHydrateTriesAtOnceWithoutWaitingOutTheBackoff() async throws {
        let core = Self.needing()
        core.state.withLock { $0.hydrateFails = Self.offline }
        let rig = Self.rig(core)
        try await eventually("first try") { rig.hydrations == 1 }
        try await rig.passCopyWait()
        _ = try await rig.nextWait()
        await rig.driver.catchUpNow()
        try await eventually("tried at once") { rig.hydrations == 2 }
        try await rig.driver.close()
    }

    @Test func aRateLimitWithALongerRetryAfterIsWaitedOutInFull() async throws {
        let core = Self.needing()
        core.state.withLock {
            $0.hydrateFails = .RateLimited(
                code: "rate_limited", message: "slow down", retryAfterSeconds: 120, server: nil)
            $0.hydrateFailsFirst = 1
        }
        let rig = Self.rig(core)
        try await eventually("first try") { rig.hydrations == 1 }
        try await rig.passCopyWait()
        let wait = try await rig.nextWait()
        #expect(wait == .seconds(120))
        rig.clock.advance(by: .seconds(119))
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.hydrations == 1, "tried again before the server allowed it")
        rig.clock.advance(by: .seconds(1))
        try await eventually("tried again") { rig.hydrations == 2 }
        try await rig.driver.close()
    }

    @Test func aRefusedKeyStopsHydratingUntilTheAppUsesAnotherKey() async throws {
        let old = Self.needing()
        old.state.withLock {
            $0.hydrateFails = .Unauthorized(code: "unauthorized", message: "no", server: nil)
        }
        let new = Self.needing()
        new.state.withLock { $0.catchUpFails = .NoCursor(message: "no cursor") }
        let rig = Self.rig(old, holder: CoreHolder(old, reopen: { _ in new }))
        try await eventually("first try") { rig.hydrations == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.clock.waiting == 0, "a refused key was tried again")
        #expect(rig.hydrations == 1)

        try await rig.driver.use(.stub("new-key"))
        try await eventually("hydrated with the new key") { new.state.withLock { $0.hydrations.count } == 1 }
        try await rig.driver.close()
    }

    @Test func aNetworkPathBecomingSatisfiedCatchesUpAtOnce() async throws {
        let rig = Self.rig()
        try await eventually("following") { rig.core.state.withLock { $0.catchUps } == 1 }
        rig.paths.satisfy()
        try await eventually("caught up") { rig.core.state.withLock { $0.catchUps } == 2 }
        try await rig.driver.close()
    }

    @Test func aWakeCatchesUpAtOnce() async throws {
        let workspace = NotificationCenter()
        let rig = Self.rig(workspace: workspace)
        try await eventually("following") { rig.core.state.withLock { $0.catchUps } == 1 }
        #if canImport(AppKit)
        workspace.post(name: NSNotification.Name("NSWorkspaceDidWakeNotification"), object: nil)
        try await eventually("caught up") { rig.core.state.withLock { $0.catchUps } == 2 }
        #endif
        try await rig.driver.close()
    }

    @Test func anItemOpenedDuringTheFirstHydrationIsPinnedAndRead() async throws {
        let core = Self.needing()
        core.state.withLock {
            $0.hydrationCompletes = false
            $0.notYetHeld = ["itm1"]
        }
        let rig = Self.rig(core)
        var threw = false
        do { _ = try await rig.copy.items.get("itm1") } catch let error as Marfa.MarfaError {
            if case .hydrationIncomplete = error { threw = true }
        }
        #expect(threw, "the item was readable before the driver pinned it")
        _ = try await rig.driver.item("itm1")
        #expect(core.state.withLock { $0.pins.contains("itm1") })
        try await rig.driver.close()
    }
}
