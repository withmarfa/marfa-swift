#if DEBUG
import Foundation
import MarfaTestSupport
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
        let target = Mutex<Rig?>(nil)
        let child = Mutex<Task<QueuedWrite?, Never>?>(nil)
        let (drained, drainedNow) = AsyncStream<Void>.makeStream()
        let rig = try await ACopyDriver.rig { _ in
            guard let rig = target.withLock({ $0 }), child.withLock({ $0 }) == nil else { return }
            let task = Task { () -> QueuedWrite? in
                // Waits until the drain that ran the hook has ended, so no drain is running to send the write for it.
                for await _ in drained { break }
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
        drainedNow.yield()
        let task = try #require(child.withLock { $0 })
        let write = try #require(await task.value)
        // The write's own drain waits on the manual clock, so only the task's `sendNow()` can send it.
        #expect(rig.fake.writes.first { $0.id == write.id }?.verdict == .accepted, "the task's write was not sent")
    }

    @Test func aCloseFromTheHookReturnsAndClosesOnceTheDrainHasSentWhatTheHookWrote() async throws {
        let target = Mutex<Rig?>(nil)
        let made = Mutex<QueuedWrite?>(nil)
        let closeReturned = Mutex(false)
        let rig = try await ACopyDriver.rig { _ in
            guard let rig = target.withLock({ $0 }), made.withLock({ $0 }) == nil else { return }
            let write = try? await rig.driver.updateAsRead(rig.id, rig.edit(["body": "b"]))
            made.withLock { $0 = write }
            await rig.driver.close()
            closeReturned.withLock { $0 = true }
        }
        target.withLock { $0 = rig }
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        await rig.driver.sendNow()
        #expect(closeReturned.withLock { $0 })
        await rig.driver.close()
        let write = try #require(made.withLock { $0 })
        #expect(rig.fake.writes.first { $0.id == write.id }?.verdict == .accepted, "the close dropped the hook's write")
        await #expect(throws: MarfaError.self) { try await rig.driver.write { _ in } }
    }

    static let roundCap = 50

    // Asks for a drain on every round, up to a cap that only ends the test when nothing else ends the drain.
    static func ask(_ rig: Rig, rounds: borrowing Mutex<Int>) async {
        let round = rounds.withLock { rounds -> Int in
            rounds += 1
            return rounds
        }
        guard round < roundCap else { return }
        await rig.driver.sendNow()
    }

    @Test func aHookThatAsksForADrainEveryRoundDoesNotKeepACloseWaiting() async throws {
        let target = Mutex<Rig?>(nil)
        let rounds = Mutex(0)
        let entered = Mutex(0)
        let rig = try await ACopyDriver.rig { _ in
            guard let rig = target.withLock({ $0 }) else { return }
            let round = entered.withLock { entered -> Int in
                entered += 1
                return entered
            }
            if round == 2 {
                // Holds the second round until the close has begun, which a write through the driver is refused by.
                while (try? await rig.driver.write { _ in }) != nil {
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
            await Self.ask(rig, rounds: rounds)
        }
        target.withLock { $0 = rig }
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let sending = Task { await rig.driver.sendNow() }
        try await eventually("the hook ran a second round") { entered.withLock { $0 } >= 2 }
        await rig.driver.close()
        await sending.value
        #expect(rounds.withLock { $0 } < Self.roundCap, "the close waited for the hook to stop asking")
    }

    @Test func aHookThatAsksForADrainEveryRoundDoesNotKeepTheSignOutDrainGoing() async throws {
        let target = Mutex<Rig?>(nil)
        let rounds = Mutex(0)
        let rig = try await ACopyDriver.rig { _ in
            guard let rig = target.withLock({ $0 }) else { return }
            await Self.ask(rig, rounds: rounds)
        }
        target.withLock { $0 = rig }
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        try rig.driver.beginSigningOut()
        await rig.driver.drainForSignOut()
        #expect(rounds.withLock { $0 } == 1, "the sign-out drain ran a round for a bare ask")
        await rig.driver.close()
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

    @Test func theSignOutDrainShowsItsCountsAndRunsAnotherRoundForAWriteSavedMeanwhile() async throws {
        let target = Mutex<Rig?>(nil)
        let made = Mutex<QueuedWrite?>(nil)
        let rig = try await ACopyDriver.rig { _ in
            guard let rig = target.withLock({ $0 }), made.withLock({ $0 }) == nil else { return }
            let write = try? await rig.driver.savingText {
                try await rig.driver.write {
                    try await $0.items.create(Draft(type: "core.note", properties: ["title": "N", "body": "n"]))
                }
            }
            made.withLock { $0 = write }
        }
        target.withLock { $0 = rig }
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        #expect(rig.driver.counts == SyncCounts(unsent: 1))
        try rig.driver.beginSigningOut()
        await rig.driver.drainForSignOut()

        let write = try #require(made.withLock { $0 })
        #expect(
            rig.fake.writes.first { $0.id == write.id }?.verdict == .accepted,
            "the write saved during the drain was not sent")
        #expect(rig.driver.counts == SyncCounts.none, "the counts still showed a write the server took")
        await rig.driver.close()
    }
}
#endif
