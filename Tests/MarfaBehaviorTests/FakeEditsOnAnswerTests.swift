#if DEBUG
import Marfa
@testable import MarfaTesting
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1)))
struct FakeEditsOnAnswer {
    final class Script: Sendable {
        private let answers = Mutex<[String: Verdict]>([:])
        private let offered = Mutex<[String: [Int64?]]>([:])

        func answer(_ write: QueuedWrite, with verdict: Verdict) { answers.withLock { $0[write.id] = verdict } }

        func versions(of write: QueuedWrite) -> [Int64?] { offered.withLock { $0[write.id] ?? [] } }

        func choose(_ write: QueuedWrite) -> Verdict? {
            offered.withLock { $0[write.id, default: []].append(write.body["version"]?.integer) }
            return answers.withLock { $0[write.id] } ?? .accepted
        }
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

        func edit(
            _ properties: JSONObject, clearing: Set<String> = [], exact: Bool = false, replace: Bool = false
        ) async throws -> QueuedWrite {
            let version = try #require(try await copy.items.get(item)).version
            return try await copy.items.update(
                item,
                Edit(
                    properties: properties, replaceProperties: replace, clearProperties: clearing,
                    baseVersion: version, exact: exact))
        }

        func entry(_ write: QueuedWrite) async throws -> QueuedWrite {
            try #require(try await copy.queue.all().first { $0.id == write.id })
        }

        func held() async throws -> Item { try #require(try await copy.items.get(item)) }
    }

    @Test
    func theSecondOfTwoQuickEditsIsSentOnTheVersionTheFirstMade() async throws {
        let setup = try await Setup()
        let first = try await setup.edit(["title": "B"])
        let second = try await setup.edit(["body": "b"])
        #expect(first.baseVersion == 1 && second.baseVersion == 1)

        let report = try await setup.copy.queue.drain()

        #expect(report.verdicts.map(\.verdict) == [.accepted, .accepted])
        #expect(setup.script.versions(of: first) == [1])
        #expect(setup.script.versions(of: second) == [2])
        let sent = try await setup.entry(second)
        #expect(sent.baseVersion == 2 && sent.body["version"] == 2)
        let held = try await setup.held()
        #expect(held.version == 3 && held.properties["title"] == "B" && held.properties["body"] == "b")
        #expect(sent.answer?.object?["item"]?.object?["version"]?.integer == 3)
        await setup.copy.close()
    }

    @Test
    func eachEditOfAChainIsSentOnTheAnswerAheadOfIt() async throws {
        let setup = try await Setup()
        let edits = [
            try await setup.edit(["title": "B"]), try await setup.edit(["body": "b"]),
            try await setup.edit(["title": "C"]),
        ]

        _ = try await setup.copy.queue.drain()

        #expect(edits.map { setup.script.versions(of: $0) } == [[1], [2], [3]])
        let held = try await setup.held()
        #expect(held.version == 4 && held.properties["title"] == "C")
        await setup.copy.close()
    }

    @Test
    func anExactEditOneVersionBehindIsSentOnTheAnswerAheadOfIt() async throws {
        let setup = try await Setup()
        let first = try await setup.edit(["title": "B"])
        let second = try await setup.edit(["body": "b"], exact: true)

        _ = try await setup.copy.queue.drain()

        #expect(setup.script.versions(of: first) == [1] && setup.script.versions(of: second) == [2])
        #expect(try await setup.entry(second).body["version_match"] == "exact")
        #expect(try await setup.held().properties["body"] == "b")
        await setup.copy.close()
    }

    @Test
    func anEditBehindARefusedEditIsSentOnTheVersionItWasQueuedOn() async throws {
        let setup = try await Setup()
        let first = try await setup.edit(["title": "B"])
        let second = try await setup.edit(["body": "b"])
        setup.script.answer(first, with: .refused(Refusal(reason: "no", code: "no")))

        _ = try await setup.copy.queue.drain()

        #expect(setup.script.versions(of: second) == [1])
        #expect(try await setup.held().version == 2)
        await setup.copy.close()
    }

    @Test
    func anEditThatReadAnEarlierValueStaysOnItsVersionWhileTheEditAheadIsOnTheLaterOne() async throws {
        let setup = try await Setup()
        _ = try await setup.edit(["body": "b"])
        _ = try await setup.copy.queue.drain()
        let ahead = try await setup.edit(["body": "c"])
        let read = try await setup.copy.items.updateAsRead(
            setup.item, Edit(properties: ["title": "X"], baseVersion: 1))
        #expect(ahead.baseVersion == 2 && read.baseVersion == 1)

        _ = try await setup.copy.queue.drain()

        #expect(setup.script.versions(of: read) == [1])
        await setup.copy.close()
    }

    private func versionOfLaterEdit(behind verdict: Verdict) async throws -> [Int64?] {
        let setup = try await Setup()
        let dead = try await setup.edit(["title": "Z"])
        setup.script.answer(dead, with: .dead)
        _ = try await setup.copy.queue.drain()
        _ = try await setup.edit(["body": "x"])
        _ = try await setup.copy.queue.drain()
        #expect(try await setup.held().version == 2)
        let ahead = try await setup.copy.items.updateAsRead(
            setup.item, Edit(properties: ["title": "Y"], baseVersion: 1))
        let later = try await setup.edit(["title": "Q"])
        #expect(ahead.baseVersion == 1 && later.baseVersion == 2)
        setup.script.answer(ahead, with: verdict)

        _ = try await setup.copy.queue.drain()

        let versions = setup.script.versions(of: later)
        await setup.copy.close()
        return versions
    }

    @Test(arguments: [
        Verdict.dead, .blocked(reason: .failingAlone), .blocked(reason: .keySpent),
        .conflicted(siblingId: "copy", fields: ["body"]), .refused(Refusal(reason: "no", code: "no")),
    ])
    func anEditSharingAPropertyWithTheEditAheadGoesBackToItsVersionWhenThatEditDoesNotLand(
        verdict: Verdict
    ) async throws {
        #expect(try await versionOfLaterEdit(behind: verdict) == [1])
    }

    @Test
    func anEditIsNotSentWhenTheEditAheadIsBlockedOnTheCredential() async throws {
        #expect(try await versionOfLaterEdit(behind: .blocked(reason: .credentialRefused)).isEmpty)
    }

    @Test
    func anEditAfterARefusedOneStaysOnItsVersionWhenTheAnswerChangedWhatItRead() async throws {
        let setup = try await Setup()
        _ = try await setup.edit(["title": "B"])
        let second = try await setup.edit(["title": "C"])
        let third = try await setup.edit(["title": "D"])
        setup.script.answer(second, with: .refused(Refusal(reason: "no", code: "no")))

        _ = try await setup.copy.queue.drain()

        #expect(setup.script.versions(of: third) == [1])
        await setup.copy.close()
    }

    @Test
    func aDeleteBehindAnEditIsSentOnTheVersionTheEditMade() async throws {
        let setup = try await Setup()
        _ = try await setup.edit(["title": "B"])
        let delete = try await setup.copy.items.delete(setup.item)
        #expect(delete.baseVersion == 1)

        let report = try await setup.copy.queue.drain()

        #expect(report.verdicts.map(\.verdict) == [.accepted, .accepted])
        #expect(setup.script.versions(of: delete) == [2])
        #expect(try await setup.entry(delete).baseVersion == 2)
        await setup.copy.close()
    }

    @Test
    func aDeleteStaysOnItsVersionWhereTheAnswerDiffersFromTheItemItRead() async throws {
        let setup = try await Setup()
        let first = try await setup.edit(["title": "B"])
        let delete = try await setup.copy.items.delete(setup.item)
        // An edit slipped in behind the delete would change the row it read; a refused one ahead leaves it as it was.
        setup.script.answer(first, with: .refused(Refusal(reason: "no", code: "no")))

        _ = try await setup.copy.queue.drain()

        #expect(setup.script.versions(of: delete) == [1])
        await setup.copy.close()
    }

    @Test
    func aTrashNamedBehindAnEditIsSentOnTheVersionTheEditMade() async throws {
        let setup = try await Setup()
        _ = try await setup.edit(["title": "B"])
        let trash = try await setup.copy.items.trashNamed(setup.item)
        #expect(trash.baseVersion == 1)

        let report = try await setup.copy.queue.drain()

        #expect(report.verdicts.map(\.verdict) == [.accepted, .accepted])
        #expect(setup.script.versions(of: trash) == [2])
        #expect(try await setup.entry(trash).baseVersion == 2)
        await setup.copy.close()
    }

    @Test
    func aTrashNamedStaysOnItsVersionWhereTheAnswerDiffersFromTheItemItRead() async throws {
        let setup = try await Setup()
        let first = try await setup.edit(["title": "B"])
        let trash = try await setup.copy.items.trashNamed(setup.item)
        setup.script.answer(first, with: .refused(Refusal(reason: "no", code: "no")))

        _ = try await setup.copy.queue.drain()

        #expect(setup.script.versions(of: trash) == [1])
        await setup.copy.close()
    }

    @Test
    func anEditBehindAnEditAnsweredMergedThrowsUnsupportedBeforeTakingTheAnswer() async throws {
        let setup = try await Setup()
        let first = try await setup.edit(["title": "B"])
        let second = try await setup.edit(["body": "b"])
        setup.script.answer(first, with: .merged(fields: []))

        await #expect(
            throws: FakeCopyError.unsupported(
                call: "an edit of an item behind another edit of it answered merged (edit-not-on-unheld-answer)")
        ) { try await setup.copy.queue.drain() }

        #expect(try await setup.entry(first).verdict == nil)
        #expect(try await setup.entry(second).baseVersion == 1)
        await setup.copy.close()
    }

    @Test
    func anEditThatSendsItsPropertiesWholeThrowsUnsupportedWhereItWouldMove() async throws {
        let setup = try await Setup()
        _ = try await setup.edit(["title": "B"])
        _ = try await setup.edit(["title": "C", "body": "c"], replace: true)

        await #expect(
            throws: FakeCopyError.unsupported(
                call: "an edit of an item behind another edit of it that sends its properties whole"
                    + " (whole-moved-onto-answer)")
        ) { try await setup.copy.queue.drain() }
        await setup.copy.close()
    }

    @Test
    func anEditCarryingAPropertyAtTheValueItReadThrowsUnsupportedWhereItWouldMove() async throws {
        let setup = try await Setup()
        _ = try await setup.edit(["title": "B"])
        _ = try await setup.edit(["title": "B", "body": "b"])

        await #expect(
            throws: FakeCopyError.unsupported(
                call: "an edit of an item behind another edit of it carrying a property at the value it read"
                    + " (edit-drops-unchanged)")
        ) { try await setup.copy.queue.drain() }
        await setup.copy.close()
    }

    @Test
    func anEditClearingAPropertyItReadNoValueForThrowsUnsupportedWhereItWouldMove() async throws {
        let setup = try await Setup()
        _ = try await setup.edit(["title": "B"])
        _ = try await setup.edit(["body": "z"], clearing: ["nothere"])

        await #expect(
            throws: FakeCopyError.unsupported(
                call: "an edit of an item behind another edit of it clearing a property it read no value for"
                    + " (edit-drops-unchanged)")
        ) { try await setup.copy.queue.drain() }
        await setup.copy.close()
    }

    @Test
    func aWriteTheFakeCannotAnswerIsLeftUnsentWithNoVerdict() async throws {
        let setup = try await Setup()
        let first = try await setup.edit(["title": "B"])
        _ = try await setup.edit(["body": "z"], replace: true)
        #expect(!setup.fake.sentWrites.contains(first.id))

        await #expect(throws: FakeCopyError.self) { try await setup.copy.queue.drain() }

        #expect(!setup.fake.sentWrites.contains(first.id))
        let left = try await setup.entry(first)
        #expect(left.verdict == nil && left.baseVersion == 1)
        await setup.copy.close()
    }
}
#endif
