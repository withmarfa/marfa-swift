#if DEBUG
import Foundation
import Marfa
import MarfaTesting
import Testing

/// How the queue holds a write behind one the server has not taken, as the core does.
///
/// The core queues a write to an item with the item's creates that are unanswered, blocked or dead among what it
/// depends on, and an edge write with the creates of the edge, of the item that showed the edge and of its ends. A
/// write held behind a create that is blocked waits, marked `awaiting_dependency`, which a copy shows as no verdict
/// and `waiting`. A write behind a create that is dead or withdrawn is refused unsent. A write behind a blocked or
/// dead write that is no create depends on nothing and goes, though it follows that write in the queue.
///
/// A real copy blocks or kills a write only for a server's own reasons, so the fake's verdict chooser stands for
/// them where a test needs one.
@Suite(.timeLimit(.minutes(1)))
struct FakeHeldBehindCreate {
    /// The answers that leave a write blocked or dead, which `queue.withdraw` takes out of the queue.
    static let stuck: [Verdict] = [
        .dead, .blocked(reason: .keySpent), .blocked(reason: .ancestorUnavailable),
        .blocked(reason: .conflictUnresolved), .blocked(reason: .failingAlone), .blocked(reason: .instanceChanged),
        .blocked(reason: .recordUnread),
        .blocked(reason: .serverRestored),
    ]

    /// Answers `write` with `answer` and every other write as accepted.
    static func stick(_ write: QueuedWrite, with answer: Verdict, in fake: FakeCopy) {
        let id = write.id
        fake.verdict = { $0.id == id ? answer : .accepted }
    }

    static func note(in copy: WorkingCopy, edges: [String: [String]] = [:]) async throws -> QueuedWrite {
        try await copy.items.create(Draft(type: "core.note", properties: ["title": "A", "body": "b"], edges: edges))
    }

    /// Writes to the item of `create`, one of each kind that can wait behind it.
    static func laterWrites(to create: QueuedWrite, in copy: WorkingCopy) async throws -> [QueuedWrite] {
        let id = try #require(create.itemId)
        return [
            try await copy.items.update(id, Edit(properties: ["title": "B"], baseVersion: 0)),
            try await copy.tags.add("x", to: id),
            try await copy.metadata.replaceTags(of: id, with: ["y", "z"]),
            try await copy.items.transition(id, to: .archived),
            try await copy.items.delete(id),
            try await copy.items.restore(id),
        ]
    }

    static func entry(_ write: QueuedWrite, in copy: WorkingCopy) async throws -> QueuedWrite {
        try #require(try await copy.queue.all().first { $0.id == write.id })
    }

    /// A refusal's reason, or nil for any other state.
    static func refusedBecause(_ write: QueuedWrite) -> String? {
        if case .refused(let refusal)? = write.verdict { refusal.reason } else { nil }
    }

    /// Whether `write` waits, as a write behind a blocked create does, or is refused unsent as one behind a dead one.
    static func expectBehind(_ answer: Verdict, _ write: QueuedWrite, kind: String, in copy: WorkingCopy) async throws {
        let held = try await entry(write, in: copy)
        if answer == .dead {
            #expect(refusedBecause(held) == "the \(kind) it waits for was dead", "\(write.kind)")
        } else {
            #expect(held.verdict == nil && held.waiting, "\(write.kind)")
        }
    }

    @Test(arguments: CopyKind.allCases)
    func aLaterWriteToAnItemNamesTheItemsUnansweredCreate(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let create = try await Self.note(in: copy)
        var ahead = create
        for write in try await Self.laterWrites(to: create, in: copy) {
            #expect(write.dependsOn == [create.id], "\(write.kind)")
            #expect(write.follows == ahead.id, "\(write.kind)")
            ahead = write
        }
        await copy.close()
    }

    @Test(arguments: stuck)
    func laterWritesToAnItemWaitOrAreRefusedWithItsStuckCreate(answer: Verdict) async throws {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let copy = fake.copy
        let create = try await Self.note(in: copy)
        Self.stick(create, with: answer, in: fake)
        let later = try await Self.laterWrites(to: create, in: copy)

        let report = try await copy.queue.drain()
        #expect(report.answered == 1)
        #expect(try await Self.entry(create, in: copy).verdict == answer)
        for write in later { try await Self.expectBehind(answer, write, kind: "create_item", in: copy) }
        #expect(report.held == (answer == .dead ? 0 : UInt64(later.count)))
        #expect(report.unsent == (answer == .dead ? UInt64(later.count) : 0))

        let again = try await copy.queue.drain()
        #expect(again.answered == 0)
        #expect(again.held == report.held)
        await copy.close()
    }

    @Test(arguments: stuck)
    func aWriteQueuedAfterTheCreateWasStuckAlsoWaits(answer: Verdict) async throws {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let copy = fake.copy
        let create = try await Self.note(in: copy)
        Self.stick(create, with: answer, in: fake)
        _ = try await copy.queue.drain()

        let late = try await copy.tags.add("late", to: try #require(create.itemId))
        #expect(late.dependsOn == [create.id])
        #expect(late.follows == create.id)
        _ = try await copy.queue.drain()
        try await Self.expectBehind(answer, late, kind: "create_item", in: copy)
        await copy.close()
    }

    @Test(arguments: stuck + [.refused(Refusal(reason: "no"))])
    func aWriteBehindABlockedDeadOrRefusedWriteThatIsNoCreateGoesButFollowsIt(answer: Verdict) async throws {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let copy = fake.copy
        let item = try await ItemsOffline.note("n", in: copy)
        _ = try await copy.queue.drain()
        let held = try #require(try await copy.items.get(item))
        let first = try await copy.items.update(item, Edit(properties: ["title": "B"], baseVersion: held.version))
        Self.stick(first, with: answer, in: fake)
        _ = try await copy.queue.drain()

        let tag = try await copy.tags.add("x", to: item)
        #expect(tag.dependsOn.isEmpty)
        #expect(tag.follows == first.id)
        _ = try await copy.queue.drain()
        #expect(try await Self.entry(first, in: copy).verdict == answer)
        #expect(try await Self.entry(tag, in: copy).verdict == .accepted)
        await copy.close()
    }

    @Test func aWriteThatFollowsARefusedOneDoesNotKeepItFromBeingDiscarded() async throws {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let copy = fake.copy
        let item = try await ItemsOffline.note("n", in: copy)
        _ = try await copy.queue.drain()
        let held = try #require(try await copy.items.get(item))
        let first = try await copy.items.update(item, Edit(properties: ["title": "B"], baseVersion: held.version))
        let tag = try await copy.tags.add("x", to: item)
        Self.stick(first, with: .refused(Refusal(reason: "no")), in: fake)
        _ = try await copy.queue.drain()

        #expect(try await copy.queue.discard(first.id))
        let left = try await copy.queue.all().map(\.id)
        #expect(!left.contains(first.id) && left.contains(tag.id))
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func anEdgeWriteNamesTheEdgesUnansweredCreate(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let from = try await ItemsOffline.note("from", in: copy)
        let to = try await ItemsOffline.note("to", in: copy)
        let create = try await copy.edges.create(from: from, to: to, type: "about")
        let edge = try #require(create.edgeId)
        let update = try #require(try await copy.edges.update(edge, EdgeEdit(["why": "w"], baseVersion: 0)))
        let delete = try await copy.edges.delete(edge)
        #expect(update.dependsOn == [create.id])
        #expect(delete.dependsOn == [create.id])
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func anEdgeWriteNamesTheCreateOfTheItemThatShowedTheEdge(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let target = try await ItemsOffline.note("target", in: copy)
        let create = try await Self.note(in: copy, edges: ["about": [target]])
        let source = try #require(create.itemId)
        let shown = try #require(try await copy.edges.from(source).first)
        let update = try #require(try await copy.edges.update(shown.id, EdgeEdit(["why": "w"], baseVersion: 0)))
        let delete = try await copy.edges.delete(shown.id)
        #expect(update.dependsOn == [create.id])
        #expect(delete.dependsOn == [create.id])
        await copy.close()
    }

    @Test(arguments: stuck)
    func anEdgeWriteWaitsOrIsRefusedWithItsStuckEdgeCreate(answer: Verdict) async throws {
        let fake = try await CopyKind.makeFake()
        let copy = fake.copy
        let from = try await ItemsOffline.note("from", in: copy)
        let to = try await ItemsOffline.note("to", in: copy)
        let create = try await copy.edges.create(from: from, to: to, type: "about")
        Self.stick(create, with: answer, in: fake)
        let edge = try #require(create.edgeId)
        let update = try #require(try await copy.edges.update(edge, EdgeEdit(["why": "w"], baseVersion: 0)))
        let delete = try await copy.edges.delete(edge)
        _ = try await copy.queue.drain()

        for write in [update, delete] { try await Self.expectBehind(answer, write, kind: "create_edge", in: copy) }
        await copy.close()
    }

    @Test(arguments: stuck)
    func anEdgeWriteWaitsOrIsRefusedWithTheStuckCreateThatShowedTheEdge(answer: Verdict) async throws {
        let fake = try await CopyKind.makeFake()
        let copy = fake.copy
        let target = try await ItemsOffline.note("target", in: copy)
        _ = try await copy.queue.drain()
        let create = try await Self.note(in: copy, edges: ["about": [target]])
        Self.stick(create, with: answer, in: fake)
        let source = try #require(create.itemId)
        let shown = try #require(try await copy.edges.from(source).first)
        let update = try #require(try await copy.edges.update(shown.id, EdgeEdit(["why": "w"], baseVersion: 0)))
        let delete = try await copy.edges.delete(shown.id)
        _ = try await copy.queue.drain()

        for write in [update, delete] { try await Self.expectBehind(answer, write, kind: "create_item", in: copy) }
        await copy.close()
    }

    @Test(arguments: stuck)
    func anEdgeCreateWaitsOrIsRefusedWithTheStuckCreateOfItsEnd(answer: Verdict) async throws {
        let fake = try await CopyKind.makeFake()
        let copy = fake.copy
        let other = try await ItemsOffline.note("other", in: copy)
        _ = try await copy.queue.drain()
        let create = try await Self.note(in: copy)
        Self.stick(create, with: answer, in: fake)
        let edge = try await copy.edges.create(from: other, to: try #require(create.itemId), type: "about")
        #expect(edge.dependsOn == [create.id])
        let tag = try await copy.tags.add("x", to: other)
        #expect(tag.dependsOn.isEmpty)
        _ = try await copy.queue.drain()

        try await Self.expectBehind(answer, edge, kind: "create_item", in: copy)
        #expect(try await Self.entry(tag, in: copy).verdict == .accepted)
        await copy.close()
    }

    @Test(arguments: stuck)
    func withdrawingAStuckCreateRefusesTheWritesStillWaitingBehindIt(answer: Verdict) async throws {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let copy = fake.copy
        let create = try await Self.note(in: copy)
        Self.stick(create, with: answer, in: fake)
        let later = try await Self.laterWrites(to: create, in: copy)
        _ = try await copy.queue.drain()

        #expect(try await copy.queue.withdraw(create.id) == [create.id])
        let reason = answer == .dead ? "was dead" : "was withdrawn"
        for write in later {
            let held = try await Self.entry(write, in: copy)
            #expect(Self.refusedBecause(held) == "the create_item it waits for \(reason)", "\(write.kind)")
            #expect(try await copy.queue.release(write.id) == false, "\(write.kind)")
        }
        #expect(try await copy.items.get(try #require(create.itemId)) == nil)
        await copy.close()
    }

    @Test(arguments: stuck.filter { $0 != .dead })
    func withdrawingABlockedCreateTheServerHoldsSendsTheWritesWaitingBehindItToTheItem(answer: Verdict) async throws {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let copy = fake.copy
        let create = try await Self.note(in: copy)
        let id = try #require(create.itemId)
        Self.stick(create, with: answer, in: fake)
        let later = try await Self.laterWrites(to: create, in: copy)
        _ = try await copy.queue.drain()
        fake.landedCreates = [id]

        #expect(try await copy.queue.withdraw(create.id) == [create.id])
        #expect(try await copy.items.get(id)?.version == 1)
        for write in later {
            let held = try await Self.entry(write, in: copy)
            #expect(held.verdict == nil && held.dependsOn.isEmpty, "\(write.kind)")
        }
        let edit = try await Self.entry(later[0], in: copy)
        #expect(edit.kind == .updateItem && edit.baseVersion == 1)
        #expect(edit.body["version"] == .integer(1), "the edit goes on the version the create made")
        let delete = try await Self.entry(later[4], in: copy)
        #expect(delete.kind == .deleteItem && delete.baseVersion == 1)
        let drained = try await copy.queue.drain()
        #expect(drained.verdicts.map(\.id) == later.map(\.id))
        #expect(drained.verdicts.allSatisfy { $0.verdict == .accepted })
        await copy.close()
    }

    @Test func withdrawingABlockedCreateTheServerHoldsKeepsTheItemsAndEdgesWaitingBehindIt() async throws {
        let fake = try await CopyKind.makeFake()
        let copy = fake.copy
        let other = try await ItemsOffline.note("other", in: copy)
        _ = try await copy.queue.drain()
        let create = try await Self.note(in: copy)
        let id = try #require(create.itemId)
        Self.stick(create, with: .blocked(reason: .keySpent), in: fake)
        _ = try await copy.queue.drain()
        let second = try await Self.note(in: copy, edges: ["references": [id]])
        let edge = try await copy.edges.create(from: id, to: other, type: "about")
        #expect(second.dependsOn == [create.id] && edge.dependsOn == [create.id])
        fake.landedCreates = [id]

        #expect(try await copy.queue.withdraw(create.id) == [create.id])
        let made = try #require(second.itemId)
        #expect(try await copy.items.get(made) != nil)
        #expect(try await copy.edges.from(made).map(\.toId) == [id])
        #expect(try await copy.edges.from(id).map(\.id) == [try #require(edge.edgeId)])
        await copy.close()
    }

    @Test func withdrawingAStuckEdgeCreateRefusesTheEdgeWritesBehindIt() async throws {
        let fake = try await CopyKind.makeFake()
        let copy = fake.copy
        let from = try await ItemsOffline.note("from", in: copy)
        let to = try await ItemsOffline.note("to", in: copy)
        let create = try await copy.edges.create(from: from, to: to, type: "about")
        Self.stick(create, with: .blocked(reason: .failingAlone), in: fake)
        let delete = try await copy.edges.delete(try #require(create.edgeId))
        _ = try await copy.queue.drain()

        #expect(try await copy.queue.withdraw(create.id) == [create.id])
        let held = try await Self.entry(delete, in: copy)
        #expect(Self.refusedBecause(held) == "the create_edge it waits for was withdrawn")
        await copy.close()
    }

    @Test func aWriteRefusedBehindOneRefusedForAWithdrawnCreateCannotBeReleased() async throws {
        let fake = try await CopyKind.makeFake()
        let copy = fake.copy
        let other = try await ItemsOffline.note("other", in: copy)
        _ = try await copy.queue.drain()
        let create = try await Self.note(in: copy)
        let edge = try await copy.edges.create(from: other, to: try #require(create.itemId), type: "about")
        let delete = try await copy.edges.delete(try #require(edge.edgeId))
        #expect(edge.dependsOn == [create.id] && delete.dependsOn == [edge.id])
        Self.stick(create, with: .dead, in: fake)
        _ = try await copy.queue.drain()
        let refusedEdge = try await Self.entry(edge, in: copy)
        #expect(Self.refusedBecause(refusedEdge) == "the create_item it waits for was dead")
        let refusedDelete = try await Self.entry(delete, in: copy)
        #expect(Self.refusedBecause(refusedDelete) == "the create_edge it waits for was refused")

        #expect(try await copy.queue.withdraw(create.id) == [create.id])
        #expect(try await copy.queue.release(edge.id) == false)
        #expect(try await copy.queue.release(delete.id) == false, "released to wait on a create no longer queued")
        #expect(try await Self.entry(delete, in: copy).verdict != nil)
        await copy.close()
    }

    @Test(arguments: stuck)
    func releasingAStuckCreateSendsItAgainWithTheWritesBehindIt(answer: Verdict) async throws {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let copy = fake.copy
        let create = try await Self.note(in: copy)
        Self.stick(create, with: answer, in: fake)
        let later = try await Self.laterWrites(to: create, in: copy)
        _ = try await copy.queue.drain()
        fake.verdict = { _ in .accepted }

        #expect(try await copy.queue.release(create.id) == true)
        #expect(try await Self.entry(create, in: copy).verdict == nil)
        for write in later {
            let held = try await Self.entry(write, in: copy)
            #expect(held.verdict == nil, "\(write.kind)")
            #expect(held.dependsOn == [create.id], "\(write.kind)")
        }

        let report = try await copy.queue.drain()
        #expect(report.answered == UInt64(1 + later.count))
        #expect(try await copy.queue.all().allSatisfy { $0.verdict == .accepted })
        await copy.close()
    }

    @Test func aWriteHeldBehindAnotherCannotBeReleasedAlone() async throws {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let copy = fake.copy
        let create = try await Self.note(in: copy)
        Self.stick(create, with: .blocked(reason: .failingAlone), in: fake)
        let later = try await Self.laterWrites(to: create, in: copy)
        _ = try await copy.queue.drain()
        for write in later {
            #expect(try await copy.queue.release(write.id) == false, "\(write.kind)")
            #expect(try await Self.entry(write, in: copy).waiting, "\(write.kind)")
        }
        await copy.close()
    }

    @Test func aWriteTheServerAnsweredCannotBeReleasedAndAnUnknownOneThrows() async throws {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let copy = fake.copy
        let create = try await Self.note(in: copy)
        let item = try #require(create.itemId)
        let edit = try await copy.items.update(item, Edit(properties: ["title": "B"], baseVersion: 0))
        Self.stick(edit, with: .refused(Refusal(reason: "no")), in: fake)
        _ = try await copy.queue.drain()

        #expect(try await copy.queue.release(create.id) == false)
        #expect(try await copy.queue.release(edit.id) == false)
        await #expect(throws: (any Error).self) { _ = try await copy.queue.release("absent") }
        await copy.close()
    }

    @Test func releasingByReasonReleasesEveryWriteBlockedForIt() async throws {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let copy = fake.copy
        let first = try await Self.note(in: copy)
        let second = try await Self.note(in: copy)
        let third = try await Self.note(in: copy)
        fake.verdict = { write in
            switch write.id {
            case first.id, second.id: .blocked(reason: .failingAlone)
            case third.id: .blocked(reason: .serverRestored)
            default: .accepted
            }
        }
        _ = try await copy.queue.drain()

        #expect(try await copy.queue.release(reason: .recordUnread) == 0)
        #expect(try await copy.queue.release(reason: .failingAlone) == 2)
        #expect(try await Self.entry(first, in: copy).verdict == nil)
        #expect(try await Self.entry(second, in: copy).verdict == nil)
        #expect(try await Self.entry(third, in: copy).verdict == .blocked(reason: .serverRestored))
        await copy.close()
    }

    @Test(arguments: [
        BlockedReason.conflictUnresolved, .ancestorUnavailable, .keySpent, .failingAlone, .serverRestored,
    ])
    func aBlockedWriteIsReleasedUnderAFreshKeyOnlyWhereTheCoreSpendsOne(reason: BlockedReason) async throws {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let copy = fake.copy
        let create = try await Self.note(in: copy)
        Self.stick(create, with: .blocked(reason: reason), in: fake)
        _ = try await copy.queue.drain()

        _ = try await copy.queue.release(create.id)
        let released = try await Self.entry(create, in: copy)
        let spent: [BlockedReason] = [.conflictUnresolved, .ancestorUnavailable, .keySpent]
        #expect((released.idempotencyKey != create.idempotencyKey) == spent.contains(reason))
        await copy.close()
    }
}
#endif
