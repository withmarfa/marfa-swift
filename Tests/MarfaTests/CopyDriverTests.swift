#if DEBUG
import Foundation
import MarfaTesting
import Synchronization
import Testing

@testable import Marfa

#if canImport(AppKit)
import AppKit
#endif

@Suite(.timeLimit(.minutes(1)))
struct ACopyDriver {
    static let noteType = ItemType(
        id: "core.note",
        fields: [
            TypeField(name: "body", type: "string", required: true, declaredBy: "core.note"),
            TypeField(name: "extra", type: "string", required: false, declaredBy: "core.note"),
        ], titleField: "title", bodyField: "body")

    static let pace = CopyDriver.Pace(
        editWindow: .milliseconds(300), drainDelay: .milliseconds(600), firstHydrationWait: .seconds(5),
        mostHydrationWait: .seconds(300))

    struct Rig {
        let fake: FakeCopy
        let clock: ManualClock
        let driver: CopyDriver
        let id: String
        let version: Int64

        var copy: WorkingCopy { fake.copy }

        func edit(_ properties: JSONObject = [:], clearing: Set<String> = []) -> Edit {
            Edit(properties: properties, clearProperties: clearing, baseVersion: version)
        }

        func letTimePass(_ duration: Duration) async throws {
            try await eventually("a wait was asked for") { clock.waiting > 0 }
            clock.advance(by: duration)
        }

        func stored() async throws -> [QueuedWrite] {
            try await copy.queue.all()
        }
    }

    static func rig(platform: PlatformSignals = .silent) async throws -> Rig {
        let fake = WorkingCopy.fake(itemTypes: [noteType])
        let created = try await fake.copy.items.create(
            Draft(type: "core.note", properties: ["title": "A", "body": "a"]))
        _ = try await fake.copy.queue.drain()
        _ = try await fake.copy.queue.forgetAnswered()
        let id = try #require(created.itemId)
        let version = try #require(try await fake.copy.items.get(id)).version
        let clock = ManualClock()
        let driver = CopyDriver(
            copy: fake.copy, hydrating: CopyHydration(types: ["*"], tier: .all), pace: pace, clock: .init(clock),
            platform: platform)
        return Rig(fake: fake, clock: clock, driver: driver, id: id, version: version)
    }

    // MARK: Merging

    @Test func aLaterValueOfAFieldWinsAndEveryOtherFieldSurvives() {
        let first = Edit(properties: ["title": "B", "body": "b"], baseVersion: 3, occurredAt: "2026-01-01T00:00:00Z")
        let second = Edit(properties: ["title": "C"], baseVersion: 4, tier: .feed)
        let merged = first.merged(with: second)
        #expect(merged.properties == ["title": "C", "body": "b"])
        #expect(merged.tier == .feed)
        #expect(merged.occurredAt == "2026-01-01T00:00:00Z")
        #expect(merged.baseVersion == 3)
    }

    @Test func aPropertyClearedAfterItWasSetIsClearedAndOneSetAfterItWasClearedIsSet() {
        let set = Edit(properties: ["extra": "x"], baseVersion: 1)
        let clear = Edit(clearProperties: ["extra"], baseVersion: 1)
        let cleared = set.merged(with: clear)
        #expect(cleared.properties["extra"] == nil)
        #expect(cleared.clearProperties == ["extra"])
        let reset = clear.merged(with: set)
        #expect(reset.properties["extra"] == "x")
        #expect(reset.clearProperties.isEmpty)
    }

    @Test func aNullClearsNothingSoItNeitherUndoesAnEarlierValueNorReachesTheMergedEdit() {
        let set = Edit(properties: ["extra": "x"], baseVersion: 1)
        let null = Edit(properties: ["extra": .null, "title": .null], baseVersion: 1)
        let merged = set.merged(with: null)
        #expect(merged.properties == ["extra": "x"])
        #expect(merged.clearProperties.isEmpty)
    }

    @Test func aLaterClearOfTheTimeWinsOverAnEarlierTime() {
        let timed = Edit(baseVersion: 1, occurredAt: "2026-01-01T00:00:00Z")
        let cleared = timed.merged(with: Edit(baseVersion: 1, clearOccurredAt: true))
        #expect(cleared.occurredAt == nil && cleared.clearOccurredAt)
        let timedAgain = cleared.merged(with: Edit(baseVersion: 1, occurredAt: "2026-02-02T00:00:00Z"))
        #expect(timedAgain.occurredAt == "2026-02-02T00:00:00Z" && !timedAgain.clearOccurredAt)
    }

    @Test func anEditThatSaysMoreThanFieldsIsNotCoalescible() {
        #expect(Edit(baseVersion: 1).isCoalescible)
        #expect(!Edit(baseVersion: 1, exact: true).isCoalescible)
        #expect(!Edit(replaceProperties: true, baseVersion: 1).isCoalescible)
        #expect(!Edit(baseVersion: 1, sourceId: "s").isCoalescible)
        #expect(!Edit(baseVersion: 1, type: "core.task").isCoalescible)
    }

    // MARK: Coalescing

    @Test func quickEditsToOneItemAreOneWriteCarryingEveryFieldAnyOfThemChanged() async throws {
        let rig = try await Self.rig()
        let one = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let two = try await rig.driver.update(rig.id, rig.edit(["extra": "x"]))
        let three = try await rig.driver.update(rig.id, rig.edit(["title": "C"]))
        #expect(try await rig.stored().isEmpty, "nothing is queued before the window ends")

        try await rig.letTimePass(.milliseconds(300))
        let written = try await one.queued()
        #expect(try await two.queued() == written)
        #expect(try await three.queued() == written)
        let writes = try await rig.stored()
        #expect(writes.map(\.id) == [written.id])
        let item = try #require(try await rig.copy.items.get(rig.id))
        #expect(item.properties["title"] == "C")
        #expect(item.properties["extra"] == "x")
        #expect(item.properties["body"] == "a")
    }

    @Test func aSetAndAClearOfDifferentFieldsBothSurvive() async throws {
        let rig = try await Self.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["extra": "x"]))
        try await rig.driver.flush()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        _ = try await rig.driver.update(rig.id, rig.edit(clearing: ["extra"]))
        try await rig.driver.flush()
        let item = try #require(try await rig.copy.items.get(rig.id))
        #expect(item.properties["title"] == "B")
        #expect(item.properties["extra"] == nil)
        #expect(try await rig.stored().count == 2)
    }

    @Test func editsToTwoItemsAreTwoWrites() async throws {
        let rig = try await Self.rig()
        let other = try #require(
            try await rig.driver.write {
                try await $0.items.create(Draft(type: "core.note", properties: ["title": "Z", "body": "z"]))
            }
            .itemId)
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        _ = try await rig.driver.update(other, Edit(properties: ["title": "Y"], baseVersion: 0))
        try await rig.driver.flush()
        let writes = try await rig.stored().filter { $0.kind != .createItem }
        #expect(Set(writes.compactMap(\.itemId)) == [rig.id, other])
    }

    @Test func anEditThatCannotBeFoldedIsQueuedAtOnceAfterTheOnesWaiting() async throws {
        let rig = try await Self.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let exact = try await rig.driver.update(
            rig.id, Edit(properties: ["extra": "x"], baseVersion: rig.version, exact: true))
        let writes = try await rig.stored()
        #expect(writes.count == 2)
        #expect(try await exact.queued() == writes[1])
    }

    @Test func aMergedEditTheCopyRefusesFallsBackToEachEditAndKeepsTheOnesThatAreValid() async throws {
        let rig = try await Self.rig()
        var rejected = rig.driver.rejectedEdits().makeAsyncIterator()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let bad = try await rig.driver.update(rig.id, rig.edit(clearing: ["body"]))
        try await rig.driver.flush()
        let item = try #require(try await rig.copy.items.get(rig.id))
        #expect(item.properties["title"] == "B", "the valid edit was lost with the invalid one")
        #expect(item.properties["body"] == "a")
        let refused = await rejected.next()
        #expect(refused?.itemId == rig.id)
        #expect(refused?.edit.clearProperties == ["body"])
        await #expect(throws: MarfaError.self) { _ = try await bad.queued() }
    }

    // MARK: Flush paths

    @Test func theWindowEndingQueuesTheEdit() async throws {
        let rig = try await Self.rig()
        let receipt = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        #expect(try await rig.stored().isEmpty)
        try await rig.letTimePass(.milliseconds(300))
        _ = try await receipt.queued()
        #expect(try await rig.stored().count == 1)
    }

    @Test func flushQueuesEveryWaitingEdit() async throws {
        let rig = try await Self.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        #expect(try await rig.stored().isEmpty)
        try await rig.driver.flush()
        #expect(try await rig.stored().count == 1)
    }

    @Test func aDrainQueuesTheWaitingEditsFirstAndSendsThem() async throws {
        let rig = try await Self.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let counts = await rig.driver.sendNow()
        #expect(counts == SyncCounts.none)
        #expect(rig.fake.writes.filter { $0.kind != .createItem }.count == 1)
        #expect(try await rig.copy.items.get(rig.id)?.properties["title"] == "B")
    }

    @Test func theDrainTheDriverSchedulesQueuesTheWaitingEditsBeforeItSends() async throws {
        let rig = try await Self.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        try await rig.letTimePass(.milliseconds(600))
        try await eventually("sent") {
            rig.driver.counts == SyncCounts.none
                && rig.fake.writes.contains { $0.itemId == rig.id && $0.verdict == .accepted }
        }
    }

    @Test func readingThroughTheDriverSeesWaitingEditsAndReadingTheCopyDoesNot() async throws {
        let rig = try await Self.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        #expect(try await rig.copy.items.get(rig.id)?.properties["title"] == "A")
        #expect(try await rig.driver.item(rig.id)?.properties["title"] == "B")
    }

    @Test func aWriteThroughTheDriverQueuesTheWaitingEditsForItsItemFirst() async throws {
        let rig = try await Self.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let tagged = try await rig.driver.write(affecting: rig.id) { try await $0.tags.add("t", to: rig.id) }
        let writes = try await rig.stored()
        #expect(writes.map(\.kind).first == .updateItem)
        #expect(writes.last == tagged)
    }

    @Test func closingQueuesTheWaitingEdits() async throws {
        let rig = try await Self.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        try await rig.driver.close()
        #expect(rig.fake.writes.filter { $0.kind != .createItem }.count == 1)
    }

    @Test func aClosedDriverTakesNoWrite() async throws {
        let rig = try await Self.rig()
        try await rig.driver.close()
        await #expect(throws: MarfaError.self) { _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"])) }
    }

    #if canImport(AppKit)
    @Test(arguments: [NSApplication.willResignActiveNotification, NSApplication.willTerminateNotification])
    func theAppLeavingQueuesTheWaitingEdits(notification: Notification.Name) async throws {
        let center = NotificationCenter()
        let platform = PlatformSignals(paths: PlatformSignals.silent.paths, center: center, workspace: nil)
        let rig = try await Self.rig(platform: platform)
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        #expect(rig.fake.writes.filter { $0.kind != .createItem }.isEmpty)
        center.post(name: notification, object: nil)
        if notification == NSApplication.willTerminateNotification {
            #expect(
                rig.fake.writes.filter { $0.kind != .createItem }.count == 1,
                "terminate returned before the edit was queued")
        } else {
            try await eventually("the edit was queued") { rig.fake.writes.filter { $0.kind != .createItem }.count == 1 }
        }
    }
    #endif

    // MARK: Counts

    @Test func countsAreUpdatedBeforeAWriteThroughTheDriverReturns() async throws {
        let rig = try await Self.rig()
        #expect(rig.driver.counts == SyncCounts.none)
        _ = try await rig.driver.write {
            try await $0.items.create(Draft(type: "core.note", properties: ["title": "N", "body": "n"]))
        }
        #expect(rig.driver.counts == SyncCounts(unsent: 1))
    }

    @Test func aWaitingEditCountsAsUnsentBeforeItIsQueued() async throws {
        let rig = try await Self.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        #expect(rig.driver.counts == SyncCounts(unsent: 1))
        try await rig.driver.flush()
        #expect(rig.driver.counts == SyncCounts(unsent: 1))
    }

    @Test func aWriteBehindABlockedCreateIsWaitingAndTheCreateIsStuck() async throws {
        let rig = try await Self.rig()
        rig.fake.verdict = { write in
            write.kind == .createItem
                ? .blocked(reason: .credentialRefused, refusal: Refusal(reason: "no", code: "no", message: "no"))
                : .accepted
        }
        let created = try await rig.driver.write {
            try await $0.items.create(Draft(type: "core.note", properties: ["title": "N", "body": "n"]))
        }
        let id = try #require(created.itemId)
        _ = try await rig.driver.update(id, Edit(properties: ["title": "M"], baseVersion: 0))
        let counts = await rig.driver.sendNow()
        #expect(counts == SyncCounts(unsent: 1, waiting: 1, stuck: 1))
    }

    @Test func aRefusedWriteIsStuckAndNotUnsent() async throws {
        let rig = try await Self.rig()
        rig.fake.verdict = { _ in .refused(Refusal(reason: "no", code: "no", message: "no")) }
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let counts = await rig.driver.sendNow()
        #expect(counts == SyncCounts(stuck: 1))
    }

    @Test func countChangesYieldsTheCurrentCountsThenEachChange() async throws {
        let rig = try await Self.rig()
        var changes = rig.driver.countChanges().makeAsyncIterator()
        #expect(await changes.next() == SyncCounts.none)
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        #expect(await changes.next() == SyncCounts(unsent: 1))
        await rig.driver.sendNow()
        #expect(await changes.next() == SyncCounts.none)
    }

    // MARK: Draining

    @Test func aWriteThroughTheDriverIsDrainedAfterAShortDelay() async throws {
        let rig = try await Self.rig()
        _ = try await rig.driver.write {
            try await $0.items.create(Draft(type: "core.note", properties: ["title": "N", "body": "n"]))
        }
        #expect(rig.driver.counts == SyncCounts(unsent: 1))
        try await rig.letTimePass(.milliseconds(600))
        try await eventually("drained") { rig.driver.counts == SyncCounts.none }
    }

    // MARK: Spent keys

    static func spent(_ code: String) -> Verdict {
        .blocked(reason: .keySpent, refusal: Refusal(reason: code, code: code, message: code))
    }

    @Test func aWriteBlockedOnASpentKeyIsReleasedOnceAndAcceptedUnderTheFreshKey() async throws {
        let rig = try await Self.rig()
        let answers = Mutex<[Verdict]>([Self.spent("idempotency_key_reused")])
        let keys = Mutex<[String]>([])
        rig.fake.verdict = { write in
            keys.withLock { $0.append(write.idempotencyKey) }
            return answers.withLock { $0.isEmpty ? .accepted : $0.removeFirst() }
        }
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let counts = await rig.driver.sendNow()
        #expect(counts == SyncCounts.none)
        let sent = keys.withLock { $0 }
        #expect(sent.count == 2 && Set(sent).count == 2, "the write went once more under a fresh key")
    }

    @Test func aWriteWhoseFreshKeyIsSpentTooIsNotReleasedAgain() async throws {
        let rig = try await Self.rig()
        let calls = Mutex(0)
        rig.fake.verdict = { _ in
            calls.withLock { $0 += 1 }
            return Self.spent("idempotency_key_reused")
        }
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        _ = await rig.driver.sendNow()
        _ = await rig.driver.sendNow()
        #expect(calls.withLock { $0 } == 2)
        #expect(rig.driver.counts == SyncCounts(stuck: 1))
    }
}
#endif
