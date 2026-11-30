#if DEBUG
import Marfa
import MarfaTesting
import Testing

/// What the copy shows of an edit the server answered `conflicted`, as the core does it.
///
/// The core's settle of a conflicted edit reads the item back and takes the server's row, which keeps its own value
/// where the edit collided (`queue-and-verdicts/success-conflicted`), then lays only the writes still waiting over it,
/// which are the unanswered, blocked and dead ones, so the conflicted edit is not laid. A real copy has no server to
/// answer a write, so only the fake can drain these.
@Suite(.timeLimit(.minutes(1)))
struct FakeConflictedWrites {
    typealias Setup = FakeCoveredWrites.Setup

    static let conflicted = Verdict.conflicted(siblingId: "copy", fields: ["title", "body"])

    /// An edit of the title and the body, answered `conflicted`.
    private func conflictedEdit(of item: String, in setup: Setup) async throws -> QueuedWrite {
        let version = try #require(try await setup.copy.items.get(item)).version
        let edit = try await setup.copy.items.update(
            item, Edit(properties: ["title": "B", "body": "b"], baseVersion: version))
        setup.script.answer(edit, with: Self.conflicted)
        try await setup.drain()
        return edit
    }

    @Test func aConflictedEditIsNotLaidOverTheItem() async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        let edit = try await conflictedEdit(of: item, in: setup)

        #expect(try await setup.entry(edit).verdict == Self.conflicted)
        let held = try await setup.shown(item)
        #expect(held.title == "A", "the item keeps the server's title, not the edit's")
        #expect(held.body == "a", "the item keeps the server's body, not the edit's")
        #expect(try await setup.copy.items.get(item)?.version == 1, "a conflicted edit leaves the server's version")
    }

    @Test func aWriteStillWaitingIsLaidOverTheItemWithoutTheConflictedEdit() async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        _ = try await conflictedEdit(of: item, in: setup)

        let version = try #require(try await setup.copy.items.get(item)).version
        _ = try await setup.copy.items.update(item, Edit(properties: ["title": "C"], baseVersion: version))

        let held = try await setup.shown(item)
        #expect(held.title == "C", "the waiting edit is laid")
        #expect(held.body == "a", "what only the conflicted edit set is not laid")
    }

    @Test(arguments: FakeCoveredWrites.stuck)
    func aStuckWriteIsLaidOverTheItemWithoutTheConflictedEditBeforeIt(stuck: Verdict) async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        _ = try await conflictedEdit(of: item, in: setup)

        let version = try #require(try await setup.copy.items.get(item)).version
        let later = try await setup.copy.items.update(item, Edit(properties: ["title": "C"], baseVersion: version))
        setup.script.answer(later, with: stuck)
        try await setup.drain()

        #expect(try await setup.entry(later).verdict == stuck)
        let held = try await setup.shown(item)
        #expect(held.title == "C")
        #expect(held.body == "a")
    }
}
#endif
