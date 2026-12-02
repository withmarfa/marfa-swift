#if DEBUG
import Marfa
import MarfaTesting
import Synchronization
import Testing

/// What the copy shows of a waiting exact edit once the item has moved past the version the edit names, as the core
/// does it (`queue-and-verdicts/laid-update-exact`).
///
/// The server refuses an exact edit for a version other than the item's, so the copy shows none of it, unless this
/// copy's own unanswered create or edit is ahead of it and may still land on that version. A real copy has no server
/// to answer a write, so only the fake can drain these.
@Suite(.timeLimit(.minutes(1)))
struct FakeLaidExact {
    /// Answers each write as scripted, and any other as accepted.
    final class Script: Sendable {
        private let answers = Mutex<[String: Verdict]>([:])

        func answer(_ write: QueuedWrite, with verdict: Verdict) { answers.withLock { $0[write.id] = verdict } }
        func choose(_ write: QueuedWrite) -> Verdict? { answers.withLock { $0[write.id] } ?? .accepted }
    }

    struct Setup {
        let fake: FakeCopy
        let script = Script()
        let item: String
        var copy: WorkingCopy { fake.copy }

        init() async throws {
            fake = try await CopyKind.makeFake()
            fake.verdict = { [script] in script.choose($0) }
            item = try await ItemsOffline.note("A", in: fake.copy, body: "a")
            _ = try await fake.copy.queue.drain()
        }

        func version() async throws -> Int64 { try #require(try await copy.items.get(item)).version }

        func title() async throws -> JSONValue? { try await copy.items.get(item)?.properties["title"] }

        /// An edit of the title the server leaves dead, exact or not.
        func deadEdit(_ title: String, exact: Bool) async throws {
            let edit = try await copy.items.update(
                item, Edit(properties: ["title": .string(title)], baseVersion: try await version(), exact: exact))
            script.answer(edit, with: .dead)
            _ = try await copy.queue.drain()
        }

        /// An edit of the body, taken by the server, which moves the item to its next version.
        func acceptedEdit(of property: String = "body") async throws {
            _ = try await copy.items.update(
                item, Edit(properties: [property: "c"], baseVersion: try await version()))
            _ = try await copy.queue.drain()
        }
    }

    @Test
    func aDeadExactEditShowsWhileTheItemIsStillOnItsVersion() async throws {
        let setup = try await Setup()

        try await setup.deadEdit("B", exact: true)

        #expect(try await setup.title() == "B")
        await setup.copy.close()
    }

    @Test
    func aDeadExactEditShowsNothingOnceAnAcceptedEditMovesTheItemOn() async throws {
        let setup = try await Setup()
        try await setup.deadEdit("B", exact: true)
        let before = try await setup.version()

        try await setup.acceptedEdit()

        #expect(try await setup.version() == before + 1)
        #expect(try await setup.title() == "A")
        let held = try #require(try await setup.copy.items.get(setup.item))
        #expect(held.properties["body"] == "c")
        await setup.copy.close()
    }

    @Test
    func aDeadEditThatIsNotExactStillShowsOnceTheItemMovesOn() async throws {
        let setup = try await Setup()
        try await setup.deadEdit("B", exact: false)

        try await setup.acceptedEdit()

        #expect(try await setup.title() == "B")
        await setup.copy.close()
    }

    @Test
    func aDeadExactEditShowsAgainOnceADeadEditAheadOfItIsReleased() async throws {
        let setup = try await Setup()
        let ahead = try await setup.copy.items.update(
            setup.item, Edit(properties: ["body": "b"], baseVersion: try await setup.version()))
        setup.script.answer(ahead, with: .dead)
        try await setup.deadEdit("B", exact: true)
        try await setup.acceptedEdit(of: "other")
        #expect(try await setup.title() == "A")

        // Released, the edit ahead is unanswered again and may still land on the version the exact edit names.
        #expect(try await setup.copy.queue.release(ahead.id))

        #expect(try await setup.title() == "B")
        await setup.copy.close()
    }
}
#endif
