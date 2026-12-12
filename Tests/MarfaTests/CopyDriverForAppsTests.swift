#if DEBUG
import Foundation
import MarfaTesting
import Synchronization
import Testing

@testable import Marfa

@Suite(.timeLimit(.minutes(1)))
struct ACopyDriverForApps {
    typealias Rig = ACopyDriver.Rig

    static let no = Refusal(reason: "no", code: "no", message: "no")

    static func title(_ write: QueuedWrite) -> JSONValue? {
        write.body["properties"]?.object?["title"]
    }

    @Test func withTheAppClearingAnswersAcceptedAndConflictedWritesStayAcrossDrainsAndARelaunch() async throws {
        let rig = try await ACopyDriver.rig(answeredWrites: .clearedByApp)
        rig.fake.verdict = { Self.title($0) == "C" ? .conflicted(siblingId: nil, fields: ["title"]) : .accepted }
        let accepted = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let conflicted = try await rig.driver.updateAsRead(rig.id, rig.edit(["title": "C"]))
        await rig.driver.sendNow()
        await rig.driver.sendNow()
        _ = try await ACopyDriverClearingAnswers.settledReads(rig)
        let answered = try await rig.stored()
        #expect(answered.map(\.id) == [accepted.id, conflicted.id])
        #expect(answered.map(\.verdict) == [.accepted, .conflicted(siblingId: nil, fields: ["title"])])

        let reads = rig.fake.queueReads
        let relaunched = CopyDriver(
            copy: rig.copy, hydrating: CopyHydration(types: ["*"], tier: .all), answeredWrites: .clearedByApp,
            pace: ACopyDriver.pace, clock: .init(ManualClock()), platform: .silent)
        await relaunched.sendNow()
        rig.fake.sendUpdate(CopyUpdate(reread: .everything, connection: .following))
        try await eventually("the second driver read the queue") { rig.fake.queueReads > reads + 1 }
        _ = try await ACopyDriverClearingAnswers.settledReads(rig)
        #expect(try await rig.stored() == answered)
    }

    @Test func theAppSeesARefusedWriteBeforeTheCountsShowItAndAWriteItMakesIsDrained() async throws {
        let target = Mutex<Rig?>(nil)
        let seen = Mutex<[(report: DrainReport, counts: SyncCounts)]>([])
        let made = Mutex<QueuedWrite?>(nil)
        let rig = try await ACopyDriver.rig { report in
            guard let rig = target.withLock({ $0 }) else { return }
            let driver = rig.driver
            // The copy tells its followers the queue changed, as a copy with a server does after a drain.
            let reads = rig.fake.queueReads
            rig.fake.sendUpdate(CopyUpdate(reread: .parts(Reread.Parts(queue: true)), connection: .following))
            try? await eventually("the follow read the queue") { rig.fake.queueReads > reads }
            seen.withLock { $0.append((report, driver.counts)) }
            guard made.withLock({ $0 }) == nil else { return }
            let write = try? await driver.updateAsRead(rig.id, rig.edit(["body": "b"]))
            made.withLock { $0 = write }
        }
        target.withLock { $0 = rig }
        rig.fake.verdict = { Self.title($0) == "B" ? .refused(Self.no) : .accepted }
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        await rig.driver.sendNow()

        let first = try #require(seen.withLock { $0.first })
        #expect(first.report.verdicts.map(\.verdict) == [.refused(Self.no)])
        #expect(first.counts == SyncCounts(unsent: 1), "the counts showed the refusal before the app had seen it")
        let write = try #require(made.withLock { $0 })
        #expect(rig.fake.writes.first { $0.id == write.id }?.verdict == .accepted)
        #expect(rig.driver.counts == SyncCounts(stuck: 1))
    }
}
#endif
