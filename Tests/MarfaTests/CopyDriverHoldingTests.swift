#if DEBUG
import Foundation
import MarfaCore
import Testing

@testable import Marfa

extension ACopyDriverHydrating {
    @Test func aHeldDriverQueuesButSendsFillsAndCatchesUpNothingUntilItResumes() async throws {
        let core = Self.needing()
        core.state.withLock {
            $0.hydrateFails = Self.offline
            $0.hydrateFailsFirst = 1
        }
        let rig = Self.rig(core)
        try await eventually("first try") { rig.hydrations == 1 }
        try await rig.passCopyWait()
        let retry = try await rig.nextWait()

        await rig.driver.hold()
        _ = try await rig.driver.write { _ in }
        rig.clock.advance(by: retry)
        rig.paths.report(Self.home, Self.cable)
        try await rig.settle()
        await rig.driver.sendNow()
        #expect(await rig.driver.catchUpNow() == nil)
        // Long enough for a drain or a fill to show, as they do after `resume()` below.
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.drains == 0, "a held driver drained")
        #expect(rig.hydrations == 1, "a held driver filled")
        #expect(rig.core.state.withLock { $0.catchUps } == 0, "a held driver caught up")

        rig.driver.resume()
        try await eventually("filled after resuming") { rig.hydrations == 2 }
        try await eventually("sent after resuming") { rig.sent >= 1 }
        await rig.driver.close()
    }

    // A refused edit and an unanswered create, as a drain of a fake copy leaves them.
    static func refusedAndUnanswered() async throws -> [MarfaCore.QueuedWrite] {
        let rig = try await ACopyDriver.rig()
        rig.fake.verdict = { $0.kind == .updateItem ? .refused(ACopyDriverForApps.no) : nil }
        let refused = try await rig.copy.items.update(rig.id, rig.edit(["title": "B"]))
        let unanswered = try await rig.copy.items.create(
            Draft(type: "core.note", properties: ["title": "N", "body": "n"]))
        _ = try await rig.copy.queue.drain()
        let writes = try await rig.copy.queue.all()
        #expect(writes.map(\.id) == [refused.id, unanswered.id])
        #expect(writes.map(\.verdict) == [.refused(ACopyDriverForApps.no), nil])
        await rig.driver.close()
        return writes.map(\.core)
    }

    @Test func fillingForAnotherTierKeepsAnUnansweredAndARefusedWriteAndDrains() async throws {
        let core = FakeCore.writer()
        let writes = try await Self.refusedAndUnanswered()
        core.state.withLock {
            $0.queued = writes
            $0.refused = [writes[0].id]
        }
        let rig = Self.rig(core)
        try await eventually("following") { core.state.withLock { $0.catchUps } == 1 }
        let feed = CopyHydration(types: ["app.test.entry"], tier: .feed)
        try await rig.driver.hydrate(feed)
        #expect(rig.driver.hydration == feed)
        #expect(core.state.withLock { $0.hydrationOptions?.tier } == .feed)
        try await eventually("drained after the fill") { rig.drains >= 1 }
        await rig.driver.sendNow()
        #expect(try await rig.copy.queue.all() == writes.map(Marfa.QueuedWrite.init))
        await rig.driver.close()
    }

    @Test func aFailedFillKeepsTheDriversHydrationAndItsRetryFillsWithIt() async throws {
        let core = Self.needing()
        let rig = Self.rig(core)
        try await eventually("first fill") { rig.hydrations == 1 }
        // As a fill that failed part way leaves it: the copy can catch up no more until it is filled again.
        core.state.withLock {
            $0.hydration = .never
            $0.catchUpFails = .NoCursor(message: "no cursor")
            $0.hydrateFails = Self.offline
            $0.hydrateFailsFirst = 1
        }
        let feed = CopyHydration(types: ["app.test.other"], tier: .feed)
        await #expect(throws: Marfa.MarfaError.self) { try await rig.driver.hydrate(feed) }
        #expect(rig.driver.hydration == Self.hydration)
        try await rig.passCopyWait()
        rig.clock.advance(by: try await rig.nextWait())
        try await eventually("filled again") { rig.hydrations >= 3 }
        #expect(core.state.withLock { $0.hydrations[2] } == Self.hydration.types)
        await rig.driver.close()
    }
}
#endif
