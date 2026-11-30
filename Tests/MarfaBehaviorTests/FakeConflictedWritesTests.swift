#if DEBUG
import Marfa
import MarfaTesting
import Testing

/// What the copy shows of an edit the server answered `conflicted`, as the core does it.
///
/// The core's settle of a conflicted edit reads the item back and takes the server's row, which keeps its own value
/// where the edit collided (`queue-and-verdicts/success-conflicted`), then lays the writes still waiting over it.
/// The conflicted edit itself lays the fields the verdict does not name and leaves the ones it does. A real copy has
/// no server to answer a write, so only the fake can drain these.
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

    /// The core sends this later edit to the conflicted copy.
    ///
    /// The fake holds no copy, so the drain refuses.
    @Test func aConflictedEditALaterEditContinuesIsRefused() async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        let version = try #require(try await setup.copy.items.get(item)).version
        let first = try await setup.copy.items.update(
            item, Edit(properties: ["body": "first"], baseVersion: version))
        let later = try await setup.copy.items.update(
            item, Edit(properties: ["body": "second"], baseVersion: version))
        setup.script.answer(first, with: Self.conflicted)

        await #expect(
            throws: FakeCopyError.unsupported(
                call: "a conflicted edit a later edit continues (edit-follows-copy)")
        ) { try await setup.drain() }

        #expect(try await setup.entry(first).verdict == nil, "the refusal is before the conflicted answer is stored")
        #expect(try await setup.entry(later).itemId == item)
        #expect(try await setup.entry(later).baseVersion == version)
    }

    /// A later edit of another field stays on the item.
    ///
    /// The conflicted answer set aside a different field, so this edit is not a continuation.
    @Test func aLaterEditOfAnotherFieldStaysOnTheItem() async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        let version = try #require(try await setup.copy.items.get(item)).version
        let first = try await setup.copy.items.update(
            item, Edit(properties: ["body": "first"], baseVersion: version))
        _ = try await setup.copy.items.update(item, Edit(properties: ["title": "second"], baseVersion: version))
        setup.script.answer(first, with: .conflicted(siblingId: "copy", fields: ["body"]))

        try await setup.drain()

        let held = try await setup.shown(item)
        #expect(held.title == "second")
        #expect(held.body == "a", "the conflicted body stays, and the later edit did not follow a copy")
    }

    /// Repeating the title unchanged is not a change.
    ///
    /// The body is, and the core moves that edit onto the copy.
    @Test func aLaterEditThatRepeatsAnUnchangedTitleAndChangesTheCopiedBodyIsRefused() async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        let version = try #require(try await setup.copy.items.get(item)).version
        let first = try await setup.copy.items.update(
            item, Edit(properties: ["body": "first"], baseVersion: version))
        let later = try await setup.copy.items.update(
            item, Edit(properties: ["title": "A", "body": "second"], baseVersion: version))
        setup.script.answer(first, with: .conflicted(siblingId: "copy", fields: ["body"]))

        await #expect(
            throws: FakeCopyError.unsupported(
                call: "a conflicted edit a later edit continues (edit-follows-copy)")
        ) { try await setup.drain() }

        #expect(try await setup.entry(first).verdict == nil, "the refusal is before the conflicted answer is stored")
        #expect(try await setup.entry(later).verdict == nil)
    }

    /// Swift equates these bodies and the core does not, so the later edit follows the copy.
    @Test func aLaterEditThatSendsTheCopiedBodyInDifferentBytesIsRefused() async throws {
        let composed = "\u{00E9}"
        let decomposed = "e\u{0301}"
        #expect(composed == decomposed)
        #expect(Array(composed.utf8) != Array(decomposed.utf8))
        let setup = try await Setup()
        let item = try await setup.note()
        let version = try #require(try await setup.copy.items.get(item)).version
        let first = try await setup.copy.items.update(
            item, Edit(properties: ["body": .string(composed)], baseVersion: version))
        let later = try await setup.copy.items.update(
            item, Edit(properties: ["title": "A", "body": .string(decomposed)], baseVersion: version))
        setup.script.answer(first, with: .conflicted(siblingId: "copy", fields: ["body"]))

        await #expect(
            throws: FakeCopyError.unsupported(
                call: "a conflicted edit a later edit continues (edit-follows-copy)")
        ) { try await setup.drain() }

        #expect(try await setup.entry(first).verdict == nil, "the refusal is before the conflicted answer is stored")
        #expect(try await setup.entry(later).verdict == nil)
    }

    /// A later edit that sends the body it already read has not changed it, so it stays on the item.
    @Test func aLaterEditThatSendsTheBodyItReadStaysOnTheItem() async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        let version = try #require(try await setup.copy.items.get(item)).version
        let first = try await setup.copy.items.update(
            item, Edit(properties: ["body": "first"], baseVersion: version))
        _ = try await setup.copy.items.update(item, Edit(properties: ["body": "first"], baseVersion: version))
        setup.script.answer(first, with: .conflicted(siblingId: "copy", fields: ["body"]))

        try await setup.drain()

        #expect(try await setup.entry(first).verdict == .conflicted(siblingId: "copy", fields: ["body"]))
        let held = try await setup.shown(item)
        #expect(held.title == "A")
        #expect(held.body == "first", "the later edit stayed on the item")
    }

    /// An edit read at an earlier version has no record of the row, so the core leaves it on the item.
    @Test func anEditReadAtAnEarlierVersionStaysOnTheItem() async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        let version = try #require(try await setup.copy.items.get(item)).version
        _ = try await setup.copy.items.update(item, Edit(properties: ["title": "B"], baseVersion: version))
        try await setup.drain()

        let advanced = try #require(try await setup.copy.items.get(item)).version
        let conflicted = try await setup.copy.items.update(
            item, Edit(properties: ["body": "first"], baseVersion: advanced))
        _ = try await setup.copy.items.updateAsRead(
            item, Edit(properties: ["body": "from-read"], baseVersion: version))
        setup.script.answer(conflicted, with: .conflicted(siblingId: "copy", fields: ["body"]))

        try await setup.drain()

        #expect(try await setup.entry(conflicted).verdict == .conflicted(siblingId: "copy", fields: ["body"]))
        let held = try await setup.shown(item)
        #expect(held.title == "B")
        #expect(held.body == "from-read", "the edit read earlier stayed on the item")
    }

    /// The copy holds no value of the type's link, so a change of that link from a value stays on the item.
    @Test func aLaterEditThatChangesTheLinkFromAValueStaysOnTheItem() async throws {
        let setup = try await Setup()
        try await setup.copy.declareTypes([
            [
                "id": "app.test.linked", "link_field": "vendor",
                "fields": [
                    "title": ["type": "string"], "body": ["type": "string"], "vendor": ["type": "string"],
                ],
            ]
        ])
        let item = try #require(
            try await setup.copy.items.create(
                Draft(type: "app.test.linked", properties: ["title": "A", "body": "a", "vendor": "one"])
            ).itemId)
        try await setup.drain()
        let version = try #require(try await setup.copy.items.get(item)).version
        let first = try await setup.copy.items.update(
            item, Edit(properties: ["vendor": "two"], baseVersion: version))
        _ = try await setup.copy.items.update(item, Edit(properties: ["vendor": "three"], baseVersion: version))
        setup.script.answer(first, with: .conflicted(siblingId: "copy", fields: ["vendor"]))

        try await setup.drain()

        #expect(try await setup.entry(first).verdict == .conflicted(siblingId: "copy", fields: ["vendor"]))
        #expect(try await setup.copy.items.get(item)?.properties["vendor"] == "three")
    }

    /// One edit can change a field the server kept and a field it set aside.
    ///
    /// The kept field stays on the item.
    @Test func aConflictedEditKeepsTheFieldsTheVerdictDoesNotName() async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        let version = try #require(try await setup.copy.items.get(item)).version
        let edit = try await setup.copy.items.update(
            item, Edit(properties: ["title": "B", "body": "b"], baseVersion: version))
        setup.script.answer(edit, with: .conflicted(siblingId: "copy", fields: ["body"]))
        try await setup.drain()

        let held = try await setup.shown(item)
        #expect(held.title == "B", "the title did not collide")
        #expect(held.body == "a", "the body did")
        #expect(try await setup.copy.items.get(item)?.version == 1)
    }

    /// A drain that cannot place one conflict still shows the answers it already took.
    @Test func aRefusalAlreadyTakenIsShownWhenALaterConflictCannotBePlaced() async throws {
        let setup = try await Setup()
        let first = try await setup.note()
        let second = try await setup.note()
        let firstVersion = try #require(try await setup.copy.items.get(first)).version
        let refused = try await setup.copy.items.update(
            first, Edit(properties: ["title": "Refused"], baseVersion: firstVersion))
        let version = try #require(try await setup.copy.items.get(second)).version
        let conflicted = try await setup.copy.items.update(
            second, Edit(properties: ["body": "first"], baseVersion: version))
        _ = try await setup.copy.items.update(
            second, Edit(properties: ["title": "A", "body": "second"], baseVersion: version))
        setup.script.answer(refused, with: .refused(Refusal(reason: "no")))
        setup.script.answer(conflicted, with: .conflicted(siblingId: "copy", fields: ["body"]))

        await #expect(
            throws: FakeCopyError.unsupported(
                call: "a conflicted edit a later edit continues (edit-follows-copy)")
        ) { try await setup.drain() }

        #expect(try await setup.entry(refused).verdict == .refused(Refusal(reason: "no")))
        #expect(try await setup.entry(conflicted).verdict == nil)
        #expect(try await setup.shown(first).title == "A", "the refusal was replayed before the drain threw")
    }
}
#endif
