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

    @Test func aCountReadTheFollowAsksForDuringTheHookClearsNothingUntilTheCountsShowTheDrain() async throws {
        let target = Mutex<Rig?>(nil)
        let inHook = Mutex<(queued: [String], counts: SyncCounts)?>(nil)
        let rig = try await ACopyDriver.rig { _ in
            guard let rig = target.withLock({ $0 }), inHook.withLock({ $0 }) == nil else { return }
            let reads = rig.fake.queueReads
            rig.fake.sendUpdate(CopyUpdate(reread: .parts(Reread.Parts(queue: true)), connection: .following))
            try? await eventually("the follow read the queue") { rig.fake.queueReads > reads }
            // The follow clears after its read, so give it the time to do that before looking.
            _ = try? await ACopyDriverClearingAnswers.settledReads(rig)
            let queued = (try? await rig.stored().map(\.id)) ?? []
            inHook.withLock { $0 = (queued, rig.driver.counts) }
        }
        target.withLock { $0 = rig }
        let accepted = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        await rig.driver.sendNow()

        let seen = try #require(inHook.withLock { $0 })
        #expect(seen.counts == SyncCounts(unsent: 1))
        #expect(seen.queued == [accepted.id], "the follow cleared an answer the counts did not show yet")
        #expect(rig.driver.counts == SyncCounts.none)
        #expect(try await rig.stored().isEmpty)
    }

    @Test func aTaskTheHookStartsSendsAndClosesAsAnyCallerDoesOnceTheHookHasEnded() async throws {
        for _ in 0..<3 {
            let target = Mutex<Rig?>(nil)
            let child = Mutex<Task<QueuedWrite?, Never>?>(nil)
            let rig = try await ACopyDriver.rig { _ in
                guard let rig = target.withLock({ $0 }), child.withLock({ $0 }) == nil else { return }
                let task = Task { () -> QueuedWrite? in
                    // Starts its work after the hook that made it has returned.
                    try? await Task.sleep(for: .milliseconds(50))
                    let write = try? await rig.driver.updateAsRead(rig.id, rig.edit(["body": "b"]))
                    await rig.driver.sendNow()
                    await rig.driver.close()
                    return write
                }
                child.withLock { $0 = task }
            }
            target.withLock { $0 = rig }
            _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
            await rig.driver.sendNow()
            let task = try #require(child.withLock { $0 })
            let write = try #require(await task.value)
            #expect(rig.fake.writes.first { $0.id == write.id }?.verdict == .accepted, "the task's write was not sent")
        }
    }

    @Test func aCloseDuringTheHookLetsTheDrainTheHookAskedForRunFirst() async throws {
        let target = Mutex<Rig?>(nil)
        let started = Mutex(false)
        let made = Mutex<QueuedWrite?>(nil)
        let rig = try await ACopyDriver.rig { _ in
            guard let rig = target.withLock({ $0 }), made.withLock({ $0 }) == nil else { return }
            let write = try? await rig.driver.updateAsRead(rig.id, rig.edit(["body": "b"]))
            made.withLock { $0 = write }
            await rig.driver.sendNow()
            started.withLock { $0 = true }
            // Returns only once the close has begun, which a write through the driver is refused by.
            while (try? await rig.driver.write { _ in }) != nil {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        target.withLock { $0 = rig }
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let sending = Task { await rig.driver.sendNow() }
        try await eventually("the hook asked for a drain") { started.withLock { $0 } }
        await rig.driver.close()
        await sending.value
        let write = try #require(made.withLock { $0 })
        #expect(rig.fake.writes.first { $0.id == write.id }?.verdict == .accepted, "the close dropped the drain")
    }

    @Test func theSignOutDrainShowsItsCountsAndRunsTheDrainTheHookAskedFor() async throws {
        let target = Mutex<Rig?>(nil)
        let made = Mutex<QueuedWrite?>(nil)
        let rig = try await ACopyDriver.rig { _ in
            guard let rig = target.withLock({ $0 }), made.withLock({ $0 }) == nil else { return }
            let write = try? await rig.copy.items.create(
                Draft(type: "core.note", properties: ["title": "N", "body": "n"]))
            made.withLock { $0 = write }
            await rig.driver.sendNow()
        }
        target.withLock { $0 = rig }
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        #expect(rig.driver.counts == SyncCounts(unsent: 1))
        try rig.driver.beginSigningOut()
        await rig.driver.drainForSignOut()

        let write = try #require(made.withLock { $0 })
        #expect(
            rig.fake.writes.first { $0.id == write.id }?.verdict == .accepted,
            "the drain the hook asked for did not run")
        #expect(rig.driver.counts == SyncCounts.none, "the counts still showed a write the server took")
        await rig.driver.close()
    }
}
#endif
