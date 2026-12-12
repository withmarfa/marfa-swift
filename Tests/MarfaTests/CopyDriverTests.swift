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
        drainDelay: .milliseconds(600), firstHydrationWait: .seconds(5), mostHydrationWait: .seconds(300))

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

    static func rig(
        platform: PlatformSignals = .silent, answeredWrites: CopyDriver.AnsweredWrites = .clearedByDriver,
        afterDrain: (@Sendable (DrainReport) async -> Void)? = nil
    ) async throws -> Rig {
        let fake = WorkingCopy.fake(itemTypes: [noteType])
        let created = try await fake.copy.items.create(
            Draft(type: "core.note", properties: ["title": "A", "body": "a"]))
        _ = try await fake.copy.queue.drain()
        _ = try await fake.copy.queue.forgetAnswered()
        let id = try #require(created.itemId)
        let version = try #require(try await fake.copy.items.get(id)).version
        let clock = ManualClock()
        let driver = CopyDriver(
            copy: fake.copy, hydrating: CopyHydration(types: ["*"], tier: .all), answeredWrites: answeredWrites,
            afterDrain: afterDrain, pace: pace, clock: .init(clock), platform: platform)
        return Rig(fake: fake, clock: clock, driver: driver, id: id, version: version)
    }

    // MARK: Writing

    static func updates(_ rig: Rig) -> [QueuedWrite] {
        rig.fake.writes.filter { $0.kind == .updateItem }
    }

    @Test func anEditIsInTheQueueAndTheCopyBeforeTheCallReturns() async throws {
        let rig = try await Self.rig()
        let queued = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        #expect(try await rig.stored() == [queued])
        #expect(try await rig.copy.items.get(rig.id)?.properties["title"] == "B")
        #expect(try await rig.driver.item(rig.id)?.properties["title"] == "B")
    }

    @Test func eachEditIsItsOwnWrite() async throws {
        let rig = try await Self.rig()
        let first = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let second = try await rig.driver.update(rig.id, rig.edit(["body": "b"]))
        #expect(first.id != second.id)
        #expect(try await rig.stored().count == 2)
    }

    @Test func anEditReadAtAnOlderVersionIsQueuedAsRead() async throws {
        let rig = try await Self.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        await rig.driver.sendNow()
        #expect(try await rig.copy.items.get(rig.id)?.version != rig.version)
        let write = try await rig.driver.updateAsRead(rig.id, rig.edit(["body": "b"]))
        #expect(write.kind == .updateItem)
        #expect(write.body["version"] == .integer(rig.version))
    }

    @Test func anExactEditAtAnOlderVersionIsRefused() async throws {
        let rig = try await Self.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        await rig.driver.sendNow()
        await #expect(throws: MarfaError.self) { _ = try await rig.driver.update(rig.id, rig.edit(["body": "b"])) }
    }

    @Test func anEditTheCopyRefusesThrowsAtOnceAndQueuesNothing() async throws {
        let rig = try await Self.rig()
        await #expect(throws: MarfaError.self) {
            _ = try await rig.driver.update(rig.id, rig.edit(clearing: ["body"]))
        }
        #expect(try await rig.stored().isEmpty)
    }

    @Test func aBurstOfEditsIsDrainedOnceAfterTheLastOne() async throws {
        let rig = try await Self.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        try await rig.letTimePass(.milliseconds(500))
        _ = try await rig.driver.update(rig.id, rig.edit(["body": "b"]))
        try await rig.letTimePass(.milliseconds(500))
        try await Task.sleep(for: .milliseconds(100))
        #expect(Self.updates(rig).allSatisfy { $0.verdict == nil }, "the drain ran before the burst ended")
        try await rig.letTimePass(.milliseconds(100))
        try await eventually("drained") {
            Self.updates(rig).count == 2 && Self.updates(rig).allSatisfy { $0.verdict == .accepted }
        }
    }

    @Test func aDriverThatIsReleasedLosesNoEdit() async throws {
        let rig = try await Self.rig()
        let fake = rig.fake
        let (id, version) = (rig.id, rig.version)
        var driver: CopyDriver? = CopyDriver(
            copy: fake.copy, hydrating: CopyHydration(types: ["*"], tier: .all), pace: Self.pace,
            clock: .init(ManualClock()), platform: .silent)
        weak var watched = driver
        _ = try await driver?.update(id, Edit(properties: ["title": "B"], baseVersion: version))
        driver = nil
        try await eventually("the driver was released") { watched == nil }
        #expect(Self.updates(rig).count == 1)
        #expect(try await fake.copy.items.get(id)?.properties["title"] == "B")
    }

    @Test func sendingNowSendsTheQueue() async throws {
        let rig = try await Self.rig()
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let counts = await rig.driver.sendNow()
        #expect(counts == SyncCounts.none)
        #expect(Self.updates(rig).count == 1)
        #expect(try await rig.copy.items.get(rig.id)?.properties["title"] == "B")
    }

    @Test func aClosedDriverTakesNoWrite() async throws {
        let rig = try await Self.rig()
        await rig.driver.close()
        await #expect(throws: MarfaError.self) { _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"])) }
    }

    @Test func aSecondCloseWaitsForTheFirst() async throws {
        for _ in 0..<20 {
            let rig = try await Self.rig()
            // Whichever call comes second, neither returns before the copy is closed.
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<2 {
                    group.addTask {
                        await rig.driver.close()
                        await #expect(throws: (any Error).self, "a close returned before the copy was closed") {
                            _ = try await rig.copy.items.get(rig.id)
                        }
                    }
                }
            }
        }
    }

    #if canImport(AppKit)
    @Test func theAppResigningSendsTheQueue() async throws {
        let center = NotificationCenter()
        let platform = PlatformSignals(paths: PlatformSignals.silent.paths, center: center, workspace: nil)
        let rig = try await Self.rig(platform: platform)
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        #expect(Self.updates(rig).allSatisfy { $0.verdict == nil })
        center.post(name: NSApplication.willResignActiveNotification, object: nil)
        try await eventually("the queue was sent") { Self.updates(rig).allSatisfy { $0.verdict == .accepted } }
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
        _ = try await rig.driver.updateAsRead(id, Edit(properties: ["title": "M"], baseVersion: 0))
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
