#if DEBUG
import Foundation
import MarfaCore
import MarfaTestSupport
import Testing

@testable import Marfa

extension ACopyDriverHydrating {
    static let reachChanged = MarfaCore.MarfaError.CopyExpired(
        reason: "reach_changed", message: "the key reaches other items", server: nil)
    static let canceled = MarfaCore.MarfaError.Canceled(message: "stopped")

    static func gated(_ core: FakeCore) -> DispatchSemaphore {
        let gate = DispatchSemaphore(value: 0)
        core.state.withLock { $0.refillGate = gate }
        return gate
    }

    static func following(_ core: FakeCore = .writer()) async throws -> Rig {
        let rig = rig(refusingDrainsUntilWhole(core))
        try await eventually("the driver heard the copy follow") { rig.driver.heard == .following }
        return rig
    }

    static func refills(_ rig: Rig) -> Int { rig.core.state.withLock { $0.refills } }

    static func downloading(_ rig: Rig) async throws -> Task<Void, any Error> {
        let download = Task { try await rig.driver.downloadAgain() }
        try await eventually("downloading") { rig.core.state.withLock { $0.refillGated } }
        return download
    }

    @Test func aDownloadWaitsForARunningDrainAndSendsWhatWasWrittenMeanwhileOnlyOnceItEnds() async throws {
        let rig = try await Self.following()
        let updates = Updates(rig.copy.updates())
        let drain = rig.core.holdNextDrain()
        let gate = Self.gated(rig.core)
        let sending = Task { await rig.driver.sendNow() }
        try await eventually("draining") { rig.core.aDrainWasHeld }
        let download = Task { try await rig.driver.downloadAgain() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(Self.refills(rig) == 0, "downloaded beside a drain")
        drain.signal()
        _ = await sending.value
        try await eventually("downloading") { rig.core.state.withLock { $0.refillGated } }

        try await rig.writeAndAwaitItsDrain()
        rig.clock.advance(by: ACopyDriver.pace.drainDelay)
        await rig.driver.sendNow()
        // Long enough for a drain to be tried, as the one below is within it.
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.drains == 1, "asked the copy to drain while it was being filled")
        gate.signal()
        try await download.value
        try await eventually("sent with no other write") { rig.sent == 2 }
        #expect(!updates.all.contains { if case .needsHydration = $0.connection { true } else { false } })
        #expect(rig.hydrations == 0)
        await rig.driver.close()
    }

    @Test func aDownloadWaitsForARunningFillOfTheDriversOwn() async throws {
        let (core, gate) = Self.filling()
        let rig = Self.rig(core)
        try await eventually("filling") { core.state.withLock { $0.hydrateGated } }
        let download = Task { try await rig.driver.downloadAgain() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(Self.refills(rig) == 0, "downloaded beside a fill")
        let downloadGate = Self.gated(core)
        gate.signal()
        try await eventually("downloading") { core.state.withLock { $0.refillGated } }
        let drains = rig.drains
        await rig.driver.sendNow()
        #expect(rig.drains == drains, "the fill's end was taken for the download's")
        downloadGate.signal()
        try await download.value
        #expect(rig.hydrations == 1 && Self.refills(rig) == 1)
        await rig.driver.close()
    }

    @Test(arguments: [false, true])
    func twoDownloadsAtOnceAreOneAndEndAlike(failing: Bool) async throws {
        let rig = try await Self.following()
        if failing { rig.core.state.withLock { $0.refillFailures = [(Self.offline, false)] } }
        let gate = Self.gated(rig.core)
        let first = try await Self.downloading(rig)
        let second = Task { try await rig.driver.downloadAgain() }
        try await Task.sleep(for: .milliseconds(100))
        gate.signal()
        for download in [first, second] {
            let ended = await download.result
            #expect(failing == ((try? ended.get()) == nil))
        }
        #expect(Self.refills(rig) == 1)
        await rig.driver.close()
    }

    @Test func aDownloadWhoseOwnCallerCanceledItRunsOnForTheOtherCaller() async throws {
        let rig = try await Self.following()
        rig.core.state.withLock { $0.refillFailures = [(Self.canceled, true)] }
        let gate = Self.gated(rig.core)
        let first = try await Self.downloading(rig)
        let second = Task { try await rig.driver.downloadAgain() }
        try await Task.sleep(for: .milliseconds(100))
        gate.signal()
        await #expect(throws: Marfa.MarfaError.self) { try await first.value }
        try await second.value
        #expect(Self.refills(rig) == 2)
        #expect(rig.core.state.withLock { $0.hydration } == .complete)
        await rig.driver.close()
    }

    @Test func aCanceledCallEndsAtOnceThoughAFillStillRuns() async throws {
        let (core, gate) = Self.filling()
        let rig = Self.rig(core)
        defer { gate.signal() }
        try await eventually("filling") { core.state.withLock { $0.hydrateGated } }
        let download = Task { try await rig.driver.downloadAgain() }
        try await Task.sleep(for: .milliseconds(50))
        download.cancel()
        await #expect(throws: Marfa.MarfaError.canceled(message: "the call was canceled")) {
            try await bounded("the canceled download", within: 10) { try await download.value }
        }
        #expect(Self.refills(rig) == 0)
    }

    @Test func aRefusalThatKeepsTheCopyIsToldToTheCallerAndTheDriverFillsNothingByItself() async throws {
        let rig = try await Self.following()
        rig.core.state.withLock { $0.refillFailures = [(Self.reachChanged, false)] }
        let updates = Updates(rig.copy.updates())
        await #expect {
            try await rig.driver.downloadAgain()
        } throws: {
            ($0 as? Marfa.MarfaError)?.isHydrationNeeded == true
        }
        // The witness: a write still goes, so the driver was not stopped.
        try await eventually("sent after the refusal") { rig.sent == 1 }
        rig.clock.advance(by: .seconds(600))
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.hydrations == 0, "emptied a copy the refusal kept")
        #expect(updates.all.allSatisfy { $0.connection == .following })
        await rig.driver.close()
    }

    enum AppFill: CaseIterable { case download, hydrate }

    @Test(arguments: AppFill.allCases)
    func aFillThatNeverReachedTheServerLeavesAWholeCopyToCatchUpWhenTheNetworkIsBack(_ fill: AppFill) async throws {
        let rig = try await Self.following()
        rig.core.state.withLock {
            $0.refillFailures = [(Self.offline, false)]
            $0.hydrateFails = Self.offline
        }
        await #expect(throws: Marfa.MarfaError.self) {
            switch fill {
            case .download: try await rig.driver.downloadAgain()
            case .hydrate: try await rig.driver.hydrate(Self.hydration)
            }
        }
        try await eventually("the driver heard it is offline") {
            if case .offline = rig.driver.heard { true } else { false }
        }
        let before = (rig.hydrations, rig.catchUps)
        rig.paths.report(nil, Self.home)
        rig.paths.report(Self.cable)
        try await rig.settle()
        try await eventually("caught up") { rig.catchUps == before.1 + 1 }
        #expect(rig.hydrations == before.0, "emptied a copy that was whole")
        await rig.driver.close()
    }

    @Test func theDriverCarriesOnWithADownloadALostConnectionCutShort() async throws {
        let rig = try await Self.following()
        rig.core.state.withLock {
            $0.refillFailures = [(Self.offline, true)]
            $0.hydrationCompletes = true
        }
        await #expect(throws: Marfa.MarfaError.self) { try await rig.driver.downloadAgain() }
        // The copy, now stale, refuses the drain that follows, which says it needs the hydration.
        let wait = try await rig.nextWait()
        #expect(wait == ACopyDriver.pace.firstHydrationWait)
        #expect(rig.hydrations == 0)
        rig.clock.advance(by: wait)
        try await eventually("filled again") { rig.hydrations == 1 }
        #expect(rig.core.state.withLock { $0.hydrationOptions?.types } == Self.hydration.types)
        try await eventually("sent") { rig.sent >= 1 }
        await rig.driver.close()
    }

    @Test func aDownloadIsRefusedWhileTheDriverIsHeldOrClosed() async throws {
        let rig = try await Self.following()
        await rig.driver.hold()
        await #expect(throws: Marfa.MarfaError.closed(message: "the driver is held")) {
            try await rig.driver.downloadAgain()
        }
        rig.driver.resume()
        await rig.driver.close()
        await #expect(throws: Marfa.MarfaError.closed(message: "the driver is closed")) {
            try await rig.driver.downloadAgain()
        }
        #expect(Self.refills(rig) == 0)
    }

    @Test func aDownloadFromAfterDrainDoesNotWaitForTheDrainRunningIt() async throws {
        let core = Self.refusingDrainsUntilWhole(.writer())
        let copy = WorkingCopy(holder: CoreHolder(core), hasServer: true, syncPace: .tellingAtOnce)
        let (drivers, giving) = AsyncStream<CopyDriver>.makeStream()
        let driver = CopyDriver(
            copy: copy, hydrating: Self.hydration,
            afterDrain: { _ in
                guard core.state.withLock({ $0.refills }) == 0 else { return }
                for await driver in drivers {
                    await #expect(throws: Never.self) { try await driver.downloadAgain() }
                }
            }, pace: ACopyDriver.pace, clock: .init(ManualClock()), platform: .silent)
        giving.yield(driver)
        giving.finish()
        _ = try await bounded("the drain", within: 10) { await driver.sendNow() }
        #expect(core.state.withLock { $0.refills } == 1)
        await driver.close()
    }

    @Test func aSignOutThatSendsFirstWaitsForTheDownload() async throws {
        let rig = try await Self.following()
        let gate = Self.gated(rig.core)
        let download = try await Self.downloading(rig)
        try rig.driver.beginSigningOut()
        let sending = Task { await rig.driver.drainForSignOut() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.drains == 0, "asked a copy that was being filled to drain")
        gate.signal()
        try await download.value
        try await bounded("the drain") { await sending.value }
        #expect(rig.sent == 1)
        rig.driver.endSigningOut()
        await rig.driver.close()
    }

    // The copy retries a drain that left a write undelivered by itself, whatever the driver holds back.
    @Test func aDrainTheCopyRetriesDuringADownloadShowsNoNeedOfAHydrationAndGoesAfterIt() async throws {
        let rig = try await Self.following()
        rig.core.state.withLock { $0.drained.undelivered = 1 }
        await rig.driver.sendNow()
        try await eventually("the copy waits to drain again") { rig.copyClock.waiting > 0 }
        let gate = Self.gated(rig.core)
        let download = try await Self.downloading(rig)
        rig.copyClock.advance(by: .seconds(5))
        try await eventually("the copy drained again") { rig.drains == 2 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.copy.lifecycle.connection == .following)
        gate.signal()
        try await download.value
        try await eventually("sent") { rig.sent >= 2 }
        await rig.driver.close()
    }
}
#endif
