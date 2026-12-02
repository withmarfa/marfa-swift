#if DEBUG
import Marfa
import MarfaTesting
import Synchronization
import Testing

/// What the copy shows of a waiting exact edit once the item has moved past the version the edit names, as the core
/// does it (`queue-and-verdicts/laid-update-exact`).
///
/// The server refuses an exact edit for a version other than the item's, so the copy shows none of it, unless this
/// copy's own create or edit ahead of it may still land on that version. A real copy has no server to answer a write,
/// so only the fake can drain these.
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
    func anExactEditBehindItsOwnUnansweredCreateStillShowsWhileTheCreateWaits() async throws {
        let fake = try await CopyKind.makeFake()
        let copy = fake.copy
        let created = try await copy.items.create(
            Draft(type: "core.note", properties: ["title": "A", "body": "b"], tier: .feed))
        let id = try #require(created.itemId)
        _ = try await copy.items.updateAsRead(id, Edit(properties: ["title": "B"], baseVersion: 0, exact: true))

        #expect(try await copy.items.get(id)?.properties["title"] == "B")
        await copy.close()
    }
}
#endif
