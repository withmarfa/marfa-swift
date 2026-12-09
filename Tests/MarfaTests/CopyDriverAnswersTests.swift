#if DEBUG
import Foundation
import MarfaTesting
import Synchronization
import Testing

@testable import Marfa

@Suite(.timeLimit(.minutes(1)))
struct ACopyDriverClearingAnswers {
    typealias Rig = ACopyDriver.Rig

    static let no = Refusal(reason: "no", code: "no", message: "no")

    // Reads that stop changing for a while: a clearing that announced and cleared again would keep them moving.
    static func settledReads(_ rig: Rig) async throws -> Int {
        var last = rig.fake.queueReads
        var still = 0
        try await eventually("the queue reads settled") {
            try await Task.sleep(for: .milliseconds(50))
            let now = rig.fake.queueReads
            still = now == last ? still + 1 : 0
            last = now
            return still >= 6
        }
        return last
    }

    @Test func anAcceptedWriteLeavesTheQueueAfterADrain() async throws {
        let rig = try await ACopyDriver.rig()
        let queued = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        #expect(try await rig.stored() == [queued])
        try await rig.letTimePass(.milliseconds(600))
        try await eventually("the accepted write was cleared") { try await rig.stored().isEmpty }
        #expect(rig.fake.writes.first { $0.id == queued.id }?.verdict == .accepted)
        #expect(try await rig.copy.items.get(rig.id)?.properties["title"] == "B")
    }

    @Test func aWriteNamedAsItIsMadeStaysUntilItIsNoLongerNamed() async throws {
        let rig = try await ACopyDriver.rig()
        let named = try await rig.driver.writeKeepingAnswer { [id = rig.id, edit = rig.edit(["title": "B"])] in
            try await $0.items.update(id, edit)
        }
        let other = try await rig.driver.update(rig.id, rig.edit(["body": "b"]))
        await rig.driver.sendNow()
        let stored = try await rig.stored()
        #expect(stored.map(\.id) == [named.id], "the named write stays and the other goes")
        #expect(stored.first?.verdict == .accepted)
        #expect(rig.fake.writes.first { $0.id == other.id }?.verdict == .accepted)
        await rig.driver.sendNow()
        #expect(try await rig.stored().map(\.id) == [named.id])
        await rig.driver.stopKeepingAnswers(for: [named.id])
        #expect(try await rig.stored().isEmpty)
    }

    @Test func aWriteNamedTwiceStaysUntilBothStop() async throws {
        let rig = try await ACopyDriver.rig()
        let queued = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        rig.driver.keepAnswers(for: [queued.id])
        rig.driver.keepAnswers(for: [queued.id])
        await rig.driver.sendNow()
        await rig.driver.stopKeepingAnswers(for: [queued.id])
        #expect(try await rig.stored().map(\.id) == [queued.id])
        await rig.driver.stopKeepingAnswers(for: [queued.id])
        #expect(try await rig.stored().isEmpty)
    }

    @Test func aWriteNamedBeforeItIsAnsweredStaysUntilItIsNoLongerNamed() async throws {
        let rig = try await ACopyDriver.rig()
        let queued = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        rig.driver.keepAnswers(for: [queued.id])
        try await rig.letTimePass(.milliseconds(600))
        try await eventually("answered") { try await rig.stored().first?.verdict == .accepted }
        _ = try await Self.settledReads(rig)
        #expect(try await rig.stored().map(\.id) == [queued.id])
        await rig.driver.stopKeepingAnswers(for: [queued.id])
        #expect(try await rig.stored().isEmpty)
    }

    @Test func aWriteNamedAsItIsMadeKeepsAnAnswerThatArrivesBeforeTheCallReturns() async throws {
        let rig = try await ACopyDriver.rig()
        let driver = rig.driver
        let named = try await driver.writeKeepingAnswer { [id = rig.id, edit = rig.edit(["title": "B"])] copy in
            let queued = try await copy.items.update(id, edit)
            await driver.sendNow()
            return queued
        }
        #expect(try await rig.stored().map(\.id) == [named.id])
        #expect(try await rig.stored().first?.verdict == .accepted)

        // Witness: the same write named only after the call returns has already gone.
        let late = try await driver.write { [id = rig.id, edit = rig.edit(["body": "b"])] copy in
            let queued = try await copy.items.updateAsRead(id, edit)
            await driver.sendNow()
            return queued
        }
        driver.keepAnswers(for: [late.id])
        #expect(try await !rig.stored().contains { $0.id == late.id })
    }

    @Test func refusedBlockedAndDeadWritesStay() async throws {
        let rig = try await ACopyDriver.rig()
        let answers = Mutex<[Verdict]>([
            .refused(Self.no), .blocked(reason: .failingAlone, refusal: Self.no), .dead, .refused(Self.no),
        ])
        rig.fake.verdict = { _ in answers.withLock { $0.isEmpty ? .accepted : $0.removeFirst() } }
        let withContent = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let blocked = try await rig.driver.updateAsRead(rig.id, rig.edit(["title": "C"]))
        let dead = try await rig.driver.updateAsRead(rig.id, rig.edit(["title": "D"]))
        let refusedTag = try await rig.driver.write { [id = rig.id] in try await $0.tags.add("t", to: id) }
        let accepted = try await rig.driver.write { [id = rig.id] in try await $0.tags.add("u", to: id) }
        await rig.driver.sendNow()
        let stored = try await rig.stored()
        #expect(stored.map(\.id) == [withContent.id, blocked.id, dead.id, refusedTag.id])
        let verdicts: [Verdict?] = [
            .refused(Self.no), .blocked(reason: .failingAlone, refusal: Self.no), .dead, .refused(Self.no),
        ]
        #expect(stored.map(\.verdict) == verdicts)
        #expect(rig.fake.writes.first { $0.id == accepted.id }?.verdict == .accepted)
    }

    @Test func countsStayRightAfterClearing() async throws {
        let rig = try await ACopyDriver.rig()
        rig.fake.verdict = { write in write.kind == .addTag ? .refused(Self.no) : .accepted }
        var changes = rig.driver.countChanges().makeAsyncIterator()
        #expect(await changes.next() == SyncCounts.none)
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        #expect(await changes.next() == SyncCounts(unsent: 1))
        _ = try await rig.driver.write { [id = rig.id] in try await $0.tags.add("t", to: id) }
        #expect(await changes.next() == SyncCounts(unsent: 2))
        let counts = await rig.driver.sendNow()
        #expect(counts == SyncCounts(stuck: 1))
        #expect(try await rig.stored().map(\.kind) == [.addTag])
        _ = try await Self.settledReads(rig)
        #expect(rig.driver.counts == SyncCounts(stuck: 1))
        #expect(await changes.next() == SyncCounts(stuck: 1))
    }

    @Test func clearingDoesNotLoop() async throws {
        let rig = try await ACopyDriver.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        try await rig.letTimePass(.milliseconds(600))
        try await eventually("the accepted write was cleared") { try await rig.stored().isEmpty }
        let settled = try await Self.settledReads(rig)

        // Witness: an update that touches the queue makes the driver read it, so a clearing that announced each time
        // would keep the reads moving.
        rig.fake.sendUpdate(CopyUpdate(reread: .parts(Reread.Parts(queue: true)), connection: .following))
        try await eventually("the driver read the queue again") { rig.fake.queueReads > settled }
        let after = try await Self.settledReads(rig)
        #expect(after - settled == 1)
    }
}
#endif
