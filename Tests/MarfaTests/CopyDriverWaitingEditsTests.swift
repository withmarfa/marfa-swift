#if DEBUG
import Foundation
import MarfaTesting
import Synchronization
import Testing

@testable import Marfa

@Suite(.timeLimit(.minutes(1)))
struct ACopyDriverWithWaitingEdits {
    static func outcome<T>(_ body: () async throws -> T) async -> Result<T, any Error> {
        do { return .success(try await body()) } catch { return .failure(error) }
    }

    static func nonCreates(_ rig: ACopyDriver.Rig) -> [QueuedWrite] {
        rig.fake.writes.filter { $0.kind != .createItem }
    }

    // MARK: Cancellation

    @Test func aCanceledReaderDoesNotLoseAnotherCallersWaitingEdit() async throws {
        let rig = try await ACopyDriver.rig()
        let receipt = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let reader = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try? await rig.driver.item(rig.id)
        }
        _ = await reader.value
        let queued = await Self.outcome { try await receipt.queued() }
        #expect((try? queued.get()) != nil, "receipt: \(queued)")
        #expect(try await rig.copy.items.get(rig.id)?.properties["title"] == "B", "the waiting edit was lost")
    }

    @Test func aCanceledFlushDoesNotLoseTheEdit() async throws {
        let rig = try await ACopyDriver.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let flusher = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await rig.driver.flush()
        }
        _ = try? await flusher.value
        try await rig.driver.flush()
        #expect(try await rig.copy.items.get(rig.id)?.properties["title"] == "B")
    }

    @Test func theTimerThatFiredIsNotCanceledByItsOwnFlush() async throws {
        let rig = try await ACopyDriver.rig()
        let receipt = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        try await rig.letTimePass(.milliseconds(300))
        _ = try await receipt.queued()
        #expect(try await rig.copy.items.get(rig.id)?.properties["title"] == "B")
    }

    // MARK: Version moves

    @Test func anEditWaitingWhileTheHeldVersionMovesIsNotLost() async throws {
        let rig = try await ACopyDriver.rig()
        let receipt = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        _ = try await rig.copy.items.update(rig.id, Edit(properties: ["extra": "x"], baseVersion: rig.version))
        _ = try await rig.copy.queue.drain()
        let moved = try #require(try await rig.copy.items.get(rig.id)).version
        #expect(moved > rig.version)
        try await rig.driver.flush()
        let queued = await Self.outcome { try await receipt.queued() }
        #expect((try? queued.get()) != nil, "receipt: \(queued)")
        let item = try #require(try await rig.copy.items.get(rig.id))
        #expect(item.properties["title"] == "B", "the waiting edit was lost")
        #expect(item.properties["extra"] == "x")
    }

    @Test func editsReadAtTwoVersionsAreNotMergedAtTheEarlierOne() async throws {
        let rig = try await ACopyDriver.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        _ = try await rig.copy.items.update(rig.id, Edit(properties: ["body": "z"], baseVersion: rig.version))
        _ = try await rig.copy.queue.drain()
        let moved = try #require(try await rig.copy.items.get(rig.id)).version
        _ = try await rig.driver.update(rig.id, Edit(properties: ["extra": "y"], baseVersion: moved))
        try await rig.driver.flush()
        let item = try #require(try await rig.copy.items.get(rig.id))
        #expect(item.properties["extra"] == "y")
        #expect(item.properties["title"] == "B", "the first edit was lost")
        #expect(item.properties["body"] == "z")
    }

    @Test func aFieldClearedInOneMergedEditStaysClearedAndOneSetInAnotherStaysSet() async throws {
        let rig = try await ACopyDriver.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["extra": "x"]))
        try await rig.driver.flush()
        _ = try await rig.copy.queue.drain()
        let version = try #require(try await rig.copy.items.get(rig.id)).version
        let clearing = Edit(clearProperties: ["extra"], baseVersion: version)
        _ = try await rig.driver.update(rig.id, clearing)
        _ = try await rig.driver.update(rig.id, Edit(properties: ["title": "T"], baseVersion: version))
        try await rig.driver.flush()
        let item = try #require(try await rig.copy.items.get(rig.id))
        #expect(item.properties["extra"] == nil)
        #expect(item.properties["title"] == "T")
    }

    // MARK: Transient failures

    @Test func aWriteThatCannotBeQueuedNeverOvertakesTheEditWaitingForItsItem() async throws {
        let rig = try await ACopyDriver.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        rig.fake.failNextWrites(1)
        let exact = Edit(properties: ["extra": "x"], baseVersion: rig.version, exact: true)
        await #expect(throws: MarfaError.self) { _ = try await rig.driver.update(rig.id, exact) }
        #expect(Self.nonCreates(rig).isEmpty, "a write was queued past the waiting edit")
        #expect(rig.driver.counts.unsent == 1, "the waiting edit was dropped")

        try await rig.driver.flush()
        _ = try await rig.driver.update(rig.id, exact)
        let kinds = Self.nonCreates(rig).map(\.kind)
        #expect(kinds == [.updateItem, .updateItem])
        #expect(try await rig.copy.items.get(rig.id)?.properties["title"] == "B")
        #expect(try await rig.copy.items.get(rig.id)?.properties["extra"] == "x")
    }

    @Test func aWriteAffectingTheItemThrowsWhileItsWaitingEditCannotBeQueued() async throws {
        let rig = try await ACopyDriver.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        rig.fake.failNextWrites(1)
        await #expect(throws: MarfaError.self) {
            _ = try await rig.driver.write(affecting: rig.id) { try await $0.tags.add("t", to: rig.id) }
        }
        #expect(Self.nonCreates(rig).isEmpty, "the tag was queued past the waiting edit")
        _ = try await rig.driver.write(affecting: rig.id) { try await $0.tags.add("t", to: rig.id) }
        #expect(Self.nonCreates(rig).map(\.kind) == [.updateItem, .addTag])
    }

    @Test func aDeleteThroughTheDriverThrowsWhileTheItemsWaitingEditCannotBeQueued() async throws {
        let rig = try await ACopyDriver.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        rig.fake.failNextWrites(1)
        await #expect(throws: MarfaError.self) {
            _ = try await rig.driver.write(affecting: rig.id) { try await $0.items.delete(rig.id) }
        }
        #expect(Self.nonCreates(rig).isEmpty, "the delete was queued past the waiting edit")
    }

    @Test func aWaitingEditThatCouldNotBeQueuedIsTriedAgainByItsTimer() async throws {
        let rig = try await ACopyDriver.rig()
        let receipt = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        rig.fake.failNextWrites(1)
        try await rig.letTimePass(.milliseconds(300))
        try await eventually("tried again") { rig.clock.waiting > 0 }
        rig.clock.advance(by: .seconds(1))
        _ = try await receipt.queued()
        #expect(try await rig.copy.items.get(rig.id)?.properties["title"] == "B")
    }

    // MARK: Closing

    @Test func closingThrowsWhenAWaitingEditCannotBeQueuedAndSaysWhichEdit() async throws {
        let rig = try await ACopyDriver.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        rig.fake.failNextWrites(1)
        do {
            try await rig.driver.close()
            Issue.record("close dropped an edit silently")
        } catch CopyDriver.CloseError.editsNotQueued(let edits) {
            #expect(edits.map(\.itemId) == [rig.id])
            #expect(edits.first?.edit.properties["title"] == "B")
        }
    }

    @Test func aSecondCloseWaitsForTheFirstAndGetsItsResult() async throws {
        let rig = try await ACopyDriver.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        rig.fake.failNextWrites(1)
        let first = Task { try await rig.driver.close() }
        var threw = false
        do { try await rig.driver.close() } catch { threw = true }
        #expect(threw, "a second close returned without the first one's result")
        await #expect(throws: CopyDriver.CloseError.self) { try await first.value }
    }

    @Test func anEditAdmittedWhileTheDriverCloses() async throws {
        for _ in 0..<40 {
            let rig = try await ACopyDriver.rig()
            _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
            let late = Task { () -> Bool in
                (try? await rig.driver.update(rig.id, rig.edit(["extra": "x"]))) != nil
            }
            try? await rig.driver.close()
            let admitted = await late.value
            let queued = rig.fake.writes.filter { $0.kind == .updateItem }
            let carriesExtra = queued.contains { $0.body["properties"]?.object?["extra"] == "x" }
            #expect(!admitted || carriesExtra, "an edit the driver accepted was dropped by close")
        }
    }

    // MARK: Receipts

    @Test func theReceiptOfARefusedEditThrowsItsRefusalAndTheValidEditsReceiptIsItsOwnWrite() async throws {
        let rig = try await ACopyDriver.rig()
        let good = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let bad = try await rig.driver.update(rig.id, rig.edit(clearing: ["body"]))
        try await rig.driver.flush()
        let refused = await Self.outcome { try await bad.queued() }
        #expect((try? refused.get()) == nil, "a refused edit's receipt answered a queued write")
        let accepted = await Self.outcome { try await good.queued() }
        let write = try #require(try? accepted.get(), "the valid edit's receipt: \(accepted)")
        #expect(write.kind == .updateItem)
        #expect(try await rig.copy.items.get(rig.id)?.properties["title"] == "B")
    }

    @Test func aRefusedEditCanBeTakenAfterTheStreamWasNotListening() async throws {
        let rig = try await ACopyDriver.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        _ = try await rig.driver.update(rig.id, rig.edit(clearing: ["body"]))
        try await rig.driver.flush()
        let taken = rig.driver.takeRejectedEdits()
        #expect(taken.map(\.itemId) == [rig.id])
        #expect(taken.first?.edit.clearProperties == ["body"])
        #expect(rig.driver.takeRejectedEdits().isEmpty)
    }

    @Test func closingThatCannotQueueAnEditThrowsItWholeAndResolvesItsReceipt() async throws {
        let rig = try await ACopyDriver.rig()
        let receipt = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        rig.fake.failNextWrites(1)
        do {
            try await rig.driver.close()
            Issue.record("close dropped an edit silently")
        } catch CopyDriver.CloseError.editsNotQueued(let edits) {
            #expect(edits.map(\.itemId) == [rig.id])
            #expect(edits.first?.edit.properties["title"] == "B")
        }
        let queued = await Self.outcome { try await receipt.queued() }
        #expect((try? queued.get()) == nil)
    }

    @Test func aDriverThatIsClosingTakesNoNewEdit() async throws {
        let rig = try await ACopyDriver.rig()
        try await rig.driver.close()
        await #expect(throws: MarfaError.self) { _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"])) }
    }
}
#endif
