import Foundation
import MarfaCore
import MarfaTestSupport
import Network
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

        var catchUps: Int { core.state.withLock { $0.catchUps } }
        var hydrations: Int { core.state.withLock { $0.hydrations.count } }
        var drains: Int { core.state.withLock { $0.drains } }
        var sent: Int { core.state.withLock { $0.drainsSent } }

        // A write through the driver whose drain is due once the driver's clock is advanced by `drainDelay`.
        func writeAndAwaitItsDrain() async throws {
            let waiting = clock.waiting
            _ = try await driver.write { _ in }
            try await eventually("the drain was scheduled") { clock.waiting > waiting }
        }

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

        func settle() async throws {
            try await eventually("the driver waited for the network to settle") { clock.waiting > 0 }
            clock.advance(by: ACopyDriver.pace.routeSettle)
        }

        func nextWait() async throws -> Duration {
            try await eventually("a wait was asked for") { clock.waiting > 0 }
            return try #require(clock.requested.last)
        }
    }

    final class Paths: PathWatching {
        private let hear = Mutex<(@Sendable (NetworkRoute?) -> Void)?>(nil)

        func start(_ report: @escaping @Sendable (NetworkRoute?) -> Void) -> PlatformWatch {
            hear.withLock { $0 = report }
            return PlatformWatch {}
        }

        func report(_ routes: NetworkRoute?...) { for route in routes { hear.withLock { $0 }?(route) } }
    }

    static func route(_ interfaces: Int..., through gateway: IPv4Address) -> NetworkRoute {
        NetworkRoute(interfaces: interfaces, gateways: [.hostPort(host: .ipv4(gateway), port: .any)])
    }

    static let home = route(14, through: .loopback)
    static let homeWithVPN = route(14, 23, through: .loopback)
    static let cable = route(9, through: .loopback)
    static let otherWiFi = route(14, through: .broadcast)

    static func rig(
        _ core: FakeCore = .writer(), holder: CoreHolder? = nil, workspace: NotificationCenter? = nil
    ) -> Rig {
        let copyClock = ManualClock()
        let clock = ManualClock()
        let copy = WorkingCopy(
            holder: holder ?? CoreHolder(core), hasServer: true, syncPace: .tellingAtOnce, refillClock: .init(copyClock)
        )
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
        await rig.driver.close()
    }

    @Test func aCopyThatIsAlreadyHydratedIsNotHydratedAgain() async throws {
        let rig = Self.rig()
        try await eventually("following") { rig.core.state.withLock { $0.catchUps } == 1 }
        #expect(rig.hydrations == 0)
        await rig.driver.close()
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
        await rig.driver.close()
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
        await rig.driver.close()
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
        await rig.driver.close()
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
        await rig.driver.close()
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
        await rig.driver.close()
    }

    // MARK: The network and wake

    @Test func onlyANetworkThatComesBackOrLeavesAnotherWayIsAChange() {
        var routes = RouteChanges()
        let changes = [
            Self.home, Self.home, nil, nil, Self.home, Self.home, Self.cable, Self.cable, Self.home, Self.otherWiFi,
            Self.home, Self.homeWithVPN, Self.homeWithVPN, Self.home,
        ].map { routes.hear($0) }
        #expect(changes == [false, false, false, false, true, false, true, false, true, true, true, true, false, true])

        var absent = RouteChanges()
        #expect([nil, Self.home].map { absent.hear($0) } == [false, true])
    }

    @Test func aReportOfTheSameNetworkStartsNothingAndANetworkThatComesBackCatchesUpOnce() async throws {
        let rig = Self.rig()
        try await eventually("following") { rig.catchUps == 1 }
        rig.paths.report(Self.home, Self.home, Self.home)
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.clock.requested.isEmpty)
        #expect(rig.catchUps == 1)

        rig.paths.report(nil, Self.home)
        try await rig.settle()
        try await eventually("caught up") { rig.catchUps == 2 }
        await rig.driver.close()
    }

    @Test(arguments: [cable, otherWiFi, homeWithVPN])
    func anotherInterfaceOrGatewayCatchesUp(_ route: NetworkRoute) async throws {
        let rig = Self.rig()
        try await eventually("following") { rig.catchUps == 1 }
        rig.paths.report(Self.home, route)
        try await rig.settle()
        try await eventually("caught up") { rig.catchUps == 2 }
        await rig.driver.close()
    }

    @Test func aBurstOfChangesCatchesUpOnceAndALaterChangeAgain() async throws {
        let rig = Self.rig()
        try await eventually("following") { rig.catchUps == 1 }
        rig.paths.report(Self.home, nil, Self.home, Self.cable)
        try await eventually("the driver waits for the network to settle") { rig.clock.waiting == 1 }
        rig.clock.advance(by: .milliseconds(500))
        rig.paths.report(Self.otherWiFi, nil, Self.home)
        try await rig.settle()
        try await eventually("caught up") { rig.catchUps == 2 }

        rig.paths.report(Self.cable)
        try await rig.settle()
        try await eventually("caught up again") { rig.catchUps == 3 }
        #expect(rig.clock.requested == [ACopyDriver.pace.routeSettle, ACopyDriver.pace.routeSettle])
        await rig.driver.close()
    }

    @Test func aNetworkThatChangesDuringACatchUpIsCaughtUpOnAfterIt() async throws {
        let rig = Self.rig()
        try await eventually("following") { rig.catchUps == 1 }
        let hold = DispatchSemaphore(value: 0)
        defer { hold.signal() }
        rig.core.state.withLock { $0.catchUpScript = [(hold, nil)] }
        rig.paths.report(Self.home, Self.cable)
        try await rig.settle()
        try await eventually("a catch-up was held") { rig.core.state.withLock { $0.catchUpScript.isEmpty } }
        rig.paths.report(Self.home)
        try await rig.settle()
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.catchUps == 1, "the held catch-up ended")
        hold.signal()
        try await eventually("caught up on the new way out") { rig.catchUps == 3 }
        await rig.driver.close()
    }

    @Test func aCloseEndsTheWaitForTheNetworkToSettle() async throws {
        let rig = Self.rig()
        try await eventually("following") { rig.catchUps == 1 }
        rig.paths.report(Self.home, Self.cable)
        try await eventually("the driver waited") { rig.clock.waiting == 1 }
        await rig.driver.close()
        try await eventually("the wait ended") { rig.clock.waiting == 0 }
    }

    @Test func aWakeCatchesUpAtOnce() async throws {
        let workspace = NotificationCenter()
        let rig = Self.rig(workspace: workspace)
        try await eventually("following") { rig.catchUps == 1 }
        #if canImport(AppKit)
        workspace.post(name: NSNotification.Name("NSWorkspaceDidWakeNotification"), object: nil)
        try await eventually("caught up") { rig.catchUps == 2 }
        #expect(rig.clock.requested.isEmpty)
        #endif
        await rig.driver.close()
    }

    @Test func aSignaledCatchUpReadsTheSyncTimeOnlyForTheFollowers() async throws {
        let core = FakeCore.writer()
        core.state.withLock { $0.pullsAt = ALifecycle.syncs[0] }
        let rig = Self.rig(core)
        let follower = Updates(rig.copy.updates())
        try await eventually("told the first sync") { follower.isTold(ALifecycle.syncs[0]) }
        let before = rig.core.state.withLock { $0.statuses }
        rig.paths.report(Self.home)
        for (route, sync) in zip([Self.cable, Self.home], ALifecycle.syncs.dropFirst()) {
            rig.core.state.withLock { $0.pullsAt = sync }
            rig.paths.report(route)
            try await rig.settle()
            try await eventually("told the new sync") { follower.isTold(sync) }
        }
        #expect(rig.core.state.withLock { $0.statuses } == before + 2)
        await rig.driver.close()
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
        await rig.driver.close()
    }

    // The driver hears the copy only as its updates come, and an app that wakes can end the wait before the next one.
    @Test func aDriverBehindTheCopyDoesNotEmptyTheCopyAFillJustMadeWhole() async throws {
        let core = Self.needing()
        let copyClock = ManualClock()
        let clock = ManualClock()
        var pace = Lifecycle.Pace.standard
        pace.betweenUpdates = .seconds(3600)
        let copy = WorkingCopy(
            holder: CoreHolder(core), hasServer: true, syncPace: pace, refillClock: .init(copyClock))
        let driver = CopyDriver(
            copy: copy, hydrating: Self.hydration, pace: ACopyDriver.pace, clock: .init(clock), platform: .silent)
        // The first update may come before the copy knows that it needs a hydration; the second then waits its hour.
        try await eventually("the driver heard, or waits to") {
            driver.heard == .needsHydration(nil) || copy.lifecycle.needsHydration && copyClock.waiting > 0
        }
        if driver.heard == .connecting { copyClock.advance(by: pace.betweenUpdates) }
        try await eventually("filled") { copy.lifecycle.connection == .following }
        try await eventually("the driver took the fill's end") { core.state.withLock { $0.drains } >= 1 }
        #expect(driver.heard == .needsHydration(nil))
        clock.advance(by: ACopyDriver.pace.firstHydrationWait)
        // Long enough for a second hydration to begin, as the first did within it.
        try await Task.sleep(for: .milliseconds(200))
        #expect(core.state.withLock { $0.hydrations.count } == 1)
        await driver.close()
    }

    // MARK: Draining once the copy is whole

    static func refusingDrainsUntilWhole(_ core: FakeCore) -> FakeCore {
        core.state.withLock {
            $0.drainRefusedUntilWhole = true
            $0.hydrationCompletes = true
        }
        return core
    }

    static func filling() -> (FakeCore, DispatchSemaphore) {
        let core = refusingDrainsUntilWhole(needing())
        let gate = DispatchSemaphore(value: 0)
        core.state.withLock { $0.hydrateGate = gate }
        return (core, gate)
    }

    @Test func aWriteQueuedBeforeTheCopyExpiresIsSentOnceTheDriverHasHydratedIt() async throws {
        let core = Self.refusingDrainsUntilWhole(.writer())
        let rig = Self.rig(core)
        try await eventually("following") { core.state.withLock { $0.catchUps } == 1 }
        try await rig.writeAndAwaitItsDrain()
        core.state.withLock { $0.hydration = .expired }
        rig.clock.advance(by: ACopyDriver.pace.drainDelay)
        try await eventually("the drain was refused") { rig.drains >= 1 }
        try await eventually("hydrated") { rig.hydrations == 1 }
        try await eventually("sent with no other write") { rig.sent == 1 }
        await rig.driver.close()
    }

    @Test func aWriteMadeWhileTheCopyFillsIsSentOnceTheFillEnds() async throws {
        let (core, gate) = Self.filling()
        let rig = Self.rig(core)
        try await eventually("filling") { core.state.withLock { $0.hydrateGated } }
        try await rig.writeAndAwaitItsDrain()
        rig.clock.advance(by: ACopyDriver.pace.drainDelay)
        try await eventually("the drain was refused") { rig.drains == 1 }
        #expect(rig.sent == 0)
        gate.signal()
        try await eventually("sent with no other write") { rig.sent == 1 }
        await rig.driver.close()
    }

    @Test func aWriteOnAWholeCopyIsSentOnceAfterTheDrainDelay() async throws {
        let core = Self.refusingDrainsUntilWhole(.writer())
        let rig = Self.rig(core)
        try await eventually("following") { core.state.withLock { $0.catchUps } == 1 }
        try await rig.writeAndAwaitItsDrain()
        rig.clock.advance(by: ACopyDriver.pace.drainDelay - .milliseconds(1))
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.drains == 0, "drained before the delay")
        rig.clock.advance(by: .milliseconds(1))
        try await eventually("sent") { rig.sent == 1 }
        // Long enough for a second drain to show, as the one above did within it.
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.drains == 1)
        #expect(rig.hydrations == 0)
        await rig.driver.close()
    }

    @Test func aWriteWaitingOnAFailedHydrationIsSentOnlyOnceTheRetrySucceeds() async throws {
        let core = Self.refusingDrainsUntilWhole(Self.needing())
        core.state.withLock {
            $0.hydrateFails = Self.offline
            $0.hydrateFailsFirst = 1
        }
        let rig = Self.rig(core)
        try await eventually("first try") { rig.hydrations == 1 }
        try await rig.passCopyWait()
        let retry = try await rig.nextWait()
        try await rig.writeAndAwaitItsDrain()
        rig.clock.advance(by: ACopyDriver.pace.drainDelay)
        try await eventually("the drain was refused") { rig.drains == 1 }
        // Long enough for the drain to be tried again, as the refused one was within it.
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.sent == 0)
        #expect(rig.hydrations == 1)
        rig.clock.advance(by: retry - ACopyDriver.pace.drainDelay)
        try await eventually("tried again") { rig.hydrations == 2 }
        try await eventually("sent with no other write") { rig.sent == 1 }
        await rig.driver.close()
    }

    @Test func aFillEndingWhileSigningOutDrainsNothingUntilTheSignOutEnds() async throws {
        let (core, gate) = Self.filling()
        let rig = Self.rig(core)
        try await eventually("filling") { core.state.withLock { $0.hydrateGated } }
        try await rig.writeAndAwaitItsDrain()
        rig.clock.advance(by: ACopyDriver.pace.drainDelay)
        try await eventually("the drain was refused") { rig.drains == 1 }
        try rig.driver.beginSigningOut()
        gate.signal()
        try await eventually("whole") { core.state.withLock { $0.hydration == .complete } }
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.drains == 1, "drained while signing out")
        // The witness: the same copy drains once the sign-out ends.
        rig.driver.endSigningOut()
        try await eventually("sent") { rig.sent == 1 }
        await rig.driver.close()
    }

    @Test func aSignOutThatSendsFirstWaitsForAFillAndThenSends() async throws {
        let (core, gate) = Self.filling()
        let rig = Self.rig(core)
        try await eventually("filling") { core.state.withLock { $0.hydrateGated } }
        try await rig.writeAndAwaitItsDrain()
        try rig.driver.beginSigningOut()
        let sending = Task { await rig.driver.drainForSignOut() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.drains == 0, "asked a copy that was being filled to drain")
        gate.signal()
        try await bounded("the drain") { await sending.value }
        #expect(rig.sent == 1)
        rig.driver.endSigningOut()
        await rig.driver.close()
    }

    @Test func aFillEndingAfterTheDriverClosedDrainsNothing() async throws {
        let (core, gate) = Self.filling()
        let rig = Self.rig(core)
        try await eventually("filling") { core.state.withLock { $0.hydrateGated } }
        try await rig.writeAndAwaitItsDrain()
        rig.clock.advance(by: ACopyDriver.pace.drainDelay)
        try await eventually("the drain was refused") { rig.drains == 1 }
        // The count stream finishes once the driver is closed, before the copy closes.
        let counts = rig.driver.countChanges()
        let ended = Task { for await _ in counts {} }
        let closing = Task { await rig.driver.close() }
        try await bounded("the driver closing") { await ended.value }
        gate.signal()
        try await bounded("the copy closing") { await closing.value }
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.drains == 1, "drained after closing")
    }

    // Told before a key change, the need of the copy the change opened is the same, and comes within the same wait.
    @Test func aNeedToldAgainAfterAKeyChangeIsHeardAgain() async throws {
        let (old, gate) = Self.filling()
        let new = Self.refusingDrainsUntilWhole(Self.needing())
        let pull = DispatchSemaphore(value: 0)
        new.state.withLock {
            $0.catchUpFails = .NoCursor(message: "no cursor")
            $0.catchUpScript = [(pull, nil)]
        }
        let reopened = DispatchSemaphore(value: 0)
        let copyClock = ManualClock()
        let copy = WorkingCopy(
            holder: CoreHolder(
                old,
                reopen: { _ in
                    reopened.wait()
                    return new
                }), hasServer: true,
            syncPace: .standard, refillClock: .init(copyClock))
        let driver = CopyDriver(
            copy: copy, hydrating: Self.hydration, pace: ACopyDriver.pace, clock: .init(ManualClock()),
            platform: .silent)
        let need = CopyConnection.needsHydration(.noCursor(message: "no cursor"))
        let letTell = { copyClock.advance(by: Lifecycle.Pace.standard.betweenUpdates) }
        try await eventually("filling") {
            letTell()
            return old.state.withLock { $0.hydrateGated }
        }
        await driver.sendNow()
        try await eventually("the driver heard the need") {
            letTell()
            return driver.heard == need
        }
        old.state.withLock {
            $0.hydrateFails = nil
            $0.hydrateThrows = MarfaCore.MarfaError.Network(message: "offline")
        }

        let using = Task { try await driver.use(.stub("new-key")) }
        try await eventually("the key is changing") { copy.lifecycle.keyEpoch == -1 }
        gate.signal()
        // What the failed fill changed is told before the new key is in place.
        for _ in 0..<10 {
            letTell()
            try await Task.sleep(for: .milliseconds(20))
        }
        // One more update starts the wait in which the key change and the refused pull then come.
        copy.announce(Change(origin: .refreshed(.catalog), itemId: nil, edgeId: nil))
        try await Task.sleep(for: .milliseconds(100))
        reopened.signal()
        try await using.value
        pull.signal()
        try await eventually("the copy needs a hydration") { copy.lifecycle.connection == need }
        try await eventually("filled with the new key", within: 5) {
            letTell()
            return new.state.withLock { $0.hydrations.count } == 1
        }
        await driver.close()
    }

    @Test func aDownloadACopyRefusesUnaskedPutsOffNoFillOfTheDriversOwn() async throws {
        let core = Self.needing()
        core.state.withLock {
            $0.hydrateFails = Self.offline
            $0.refillFailures = Array(
                repeating: (MarfaCore.MarfaError.HydrationIncomplete(message: "not whole"), false), count: 3)
        }
        let rig = Self.rig(core)
        try await eventually("first try") { rig.hydrations == 1 }
        try await rig.passCopyWait()
        let wait = try await rig.nextWait()
        for _ in 0..<3 { await #expect(throws: Marfa.MarfaError.self) { try await rig.driver.downloadAgain() } }
        try await eventually("the driver waits again") { rig.clock.waiting > 0 }
        rig.clock.advance(by: wait)
        try await eventually("tried again when it would have", within: 5) { rig.hydrations == 2 }
        await rig.driver.close()
    }
}
