#if DEBUG
import Marfa
import MarfaTesting
import Synchronization
import Testing

/// What the copy shows of a write blocked or dead once a later write to the same item or edge is accepted, as the
/// core does it (`queue-and-verdicts/blocked-covered-effects`, `blocked-covered-persistent` and
/// `blocked-covered-release`).
///
/// The copy lays a stuck write over what the server holds, so it stops showing the effect on each field, tag or
/// state the accepted write set and keeps showing the rest. A write answered merged covers nothing. The stuck
/// write keeps its verdict and body, and a release lays and sends the whole of it again. A real copy has no server
/// to answer a write, so only the fake can drain these.
@Suite(.timeLimit(.minutes(1)))
struct FakeCoveredWrites {
    /// The answers that leave a write stuck, whose effect a later accepted write covers.
    static let stuck: [Verdict] = [.dead, .blocked(reason: .failingAlone), .blocked(reason: .conflictUnresolved)]

    /// Answers each write as scripted, and any other as accepted.
    final class Script: Sendable {
        private let answers = Mutex<[String: Verdict]>([:])
        private let sent = Mutex<[String: [JSONObject]]>([:])

        func answer(_ write: QueuedWrite, with verdict: Verdict) { answers.withLock { $0[write.id] = verdict } }

        /// The bodies the write was offered with, once for each drain that sent it.
        func bodies(of write: QueuedWrite) -> [JSONObject] { sent.withLock { $0[write.id] ?? [] } }

        func choose(_ write: QueuedWrite) -> Verdict? {
            sent.withLock { $0[write.id, default: []].append(write.body) }
            return answers.withLock { $0[write.id] } ?? .accepted
        }
    }

    struct Setup {
        let fake: FakeCopy
        let script = Script()
        var copy: WorkingCopy { fake.copy }

        init() async throws {
            fake = try await CopyKind.makeFake()
            fake.verdict = { [script] in script.choose($0) }
        }

        func drain() async throws { _ = try await copy.queue.drain() }

        func entry(_ write: QueuedWrite) async throws -> QueuedWrite {
            try #require(try await copy.queue.all().first { $0.id == write.id })
        }

        /// A note with a title and a body, taken by the server.
        func note() async throws -> String {
            let item = try await ItemsOffline.note("A", in: copy, body: "a")
            try await drain()
            return item
        }

        func shown(_ item: String) async throws -> (title: JSONValue?, body: JSONValue?) {
            let held = try #require(try await copy.items.get(item))
            return (held.properties["title"], held.properties["body"])
        }

        /// An edit of the title and the body that the server leaves stuck as `stuck`.
        func stuckEdit(of item: String, as stuck: Verdict) async throws -> QueuedWrite {
            let version = try #require(try await copy.items.get(item)).version
            let edit = try await copy.items.update(
                item, Edit(properties: ["title": "B", "body": "b"], baseVersion: version))
            script.answer(edit, with: stuck)
            try await drain()
            return edit
        }
    }

    @Test(arguments: stuck)
    func anAcceptedEditCoversTheFieldsItSetAndKeepsTheRest(stuck: Verdict) async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        let edit = try await setup.stuckEdit(of: item, as: stuck)
        let witness = try await setup.shown(item)
        #expect(witness.title == "B" && witness.body == "b", "the stuck write is laid before the later one")

        let version = try #require(try await setup.copy.items.get(item)).version
        let later = try await setup.copy.items.update(item, Edit(properties: ["title": "C"], baseVersion: version))
        try await setup.drain()

        #expect(try await setup.entry(later).verdict == .accepted)
        let held = try await setup.shown(item)
        #expect(held.title == "C")
        #expect(held.body == "b", "what the accepted edit did not set stays laid")
        let kept = try await setup.entry(edit)
        #expect(kept.verdict == stuck)
        #expect(kept.body == edit.body)
    }

    @Test(arguments: stuck)
    func aMergedEditCoversNothing(stuck: Verdict) async throws {
        let merged = Verdict.merged(fields: ["title"])
        let setup = try await Setup()
        let item = try await setup.note()
        let edit = try await setup.stuckEdit(of: item, as: stuck)
        let version = try #require(try await setup.copy.items.get(item)).version
        let later = try await setup.copy.items.update(item, Edit(properties: ["title": "C"], baseVersion: version))
        setup.script.answer(later, with: merged)
        try await setup.drain()

        #expect(try await setup.entry(later).verdict == merged)
        let held = try await setup.shown(item)
        #expect(held.title == "B", "the stuck write still shows over a merged answer")
        #expect(held.body == "b")
        #expect(try await setup.entry(edit).verdict == stuck)
    }

    @Test(arguments: stuck)
    func aCoverSurvivesClearingAnsweredWrites(stuck: Verdict) async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        _ = try await setup.stuckEdit(of: item, as: stuck)
        let version = try #require(try await setup.copy.items.get(item)).version
        _ = try await setup.copy.items.update(item, Edit(properties: ["title": "C"], baseVersion: version))
        try await setup.drain()

        let cleared = try await setup.copy.queue.forgetAnswered()
        #expect(cleared > 0, "the accepted edit was cleared")
        let held = try await setup.shown(item)
        #expect(held.title == "C")
        #expect(held.body == "b")
    }

    @Test(arguments: stuck)
    func aReleaseLaysTheWholeWriteAgainAndSendsItsWholeBody(stuck: Verdict) async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        let edit = try await setup.stuckEdit(of: item, as: stuck)
        let version = try #require(try await setup.copy.items.get(item)).version
        _ = try await setup.copy.items.update(item, Edit(properties: ["title": "C"], baseVersion: version))
        try await setup.drain()
        #expect(try await setup.shown(item).title == "C")

        #expect(try await setup.copy.queue.release(edit.id))
        let released = try await setup.entry(edit)
        #expect(released.verdict == nil)
        #expect(released.body == edit.body, "the release keeps the whole body")
        let held = try await setup.shown(item)
        #expect(held.title == "B", "the release lays the whole write over the copy again")
        #expect(held.body == "b")

        setup.script.answer(edit, with: .accepted)
        try await setup.drain()
        let bodies = setup.script.bodies(of: edit)
        #expect(bodies.count == 2)
        #expect(bodies.last == edit.body, "the whole body goes again")
        #expect(try await setup.entry(edit).verdict == .accepted)
        let taken = try await setup.shown(item)
        #expect(taken.title == "C", "the later accepted write stays the shown title")
        #expect(taken.body == "b", "the older write's body stays where the later write set none")
    }

    @Test(arguments: stuck)
    func aWithdrawTakesAStuckWriteOutAsBefore(stuck: Verdict) async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        let edit = try await setup.stuckEdit(of: item, as: stuck)
        let version = try #require(try await setup.copy.items.get(item)).version
        _ = try await setup.copy.items.update(item, Edit(properties: ["title": "C"], baseVersion: version))
        try await setup.drain()

        #expect(try await setup.copy.queue.withdraw(edit.id) == [edit.id])
        let held = try await setup.shown(item)
        #expect(held.title == "C")
        #expect(held.body == "a", "nothing of the withdrawn write is left")
    }

    @Test(arguments: stuck)
    func anAcceptedReplacementOfThePropertiesCoversEveryProperty(stuck: Verdict) async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        let version = try #require(try await setup.copy.items.get(item)).version
        let edit = try await setup.copy.items.update(item, Edit(properties: ["body": "b"], baseVersion: version))
        setup.script.answer(edit, with: stuck)
        try await setup.drain()
        #expect(try await setup.shown(item).body == "b")

        _ = try await setup.copy.items.update(
            item, Edit(properties: ["title": "C", "body": "c"], replaceProperties: true, baseVersion: version))
        try await setup.drain()

        let held = try await setup.shown(item)
        #expect(held.title == "C")
        #expect(held.body == "c")
    }

    /// A dead whole-properties edit is laid against the row it read, so a field a later merged edit added stays.
    @Test func aDeadReplacementKeepsAFieldALaterMergedEditAdded() async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        let version = try #require(try await setup.copy.items.get(item)).version
        let dead = try await setup.copy.items.update(
            item, Edit(properties: ["title": "D", "body": "d"], replaceProperties: true, baseVersion: version))
        setup.script.answer(dead, with: .dead)
        try await setup.drain()

        let next = try #require(try await setup.copy.items.get(item)).version
        let merged = try await setup.copy.items.update(
            item, Edit(properties: ["extra": "kept"], baseVersion: next))
        setup.script.answer(merged, with: .merged(fields: ["extra"]))
        try await setup.drain()

        let held = try #require(try await setup.copy.items.get(item))
        #expect(held.properties["extra"] == "kept")
        #expect(held.properties["title"] == "D")
        #expect(held.properties["body"] == "d")
    }

    /// Swift equates the two bodies, so the bytes that were sent stay, with a field the edit did not read.
    @Test func aDeadReplacementKeepsABodyWhoseBytesItChangedAndAFieldItDidNotRead() async throws {
        let composed = "\u{00E9}"
        let decomposed = "e\u{0301}"
        #expect(composed == decomposed)
        #expect(Array(composed.utf8) != Array(decomposed.utf8))
        let setup = try await Setup()
        let item = try await ItemsOffline.note("A", in: setup.copy, body: composed)
        try await setup.drain()
        let version = try #require(try await setup.copy.items.get(item)).version
        let dead = try await setup.copy.items.update(
            item,
            Edit(
                properties: ["title": "A", "body": .string(decomposed)], replaceProperties: true,
                baseVersion: version))
        setup.script.answer(dead, with: .dead)
        try await setup.drain()

        let next = try #require(try await setup.copy.items.get(item)).version
        let merged = try await setup.copy.items.update(
            item, Edit(properties: ["extra": "kept"], baseVersion: next))
        setup.script.answer(merged, with: .merged(fields: ["extra"]))
        try await setup.drain()

        let held = try #require(try await setup.copy.items.get(item))
        let body = try #require(held.properties["body"]?.string)
        #expect(Array(body.utf8) == Array(decomposed.utf8))
        #expect(held.properties["extra"] == "kept")
        #expect(held.properties["title"] == "A")
    }

    @Test(arguments: stuck)
    func anAcceptedTagCoversOnlyThatTagOfAReplacement(stuck: Verdict) async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        let replace = try await setup.copy.metadata.replaceTags(of: item, with: ["y", "z"])
        setup.script.answer(replace, with: stuck)
        try await setup.drain()
        #expect(try await setup.copy.items.get(item)?.tags == ["y", "z"])

        _ = try await setup.copy.tags.add("y", to: item)
        try await setup.drain()

        #expect(
            try await setup.copy.items.get(item)?.tags == ["z", "y"],
            "the copy holds y as the server took it, and the replacement lays the rest over it")
        #expect(try await setup.entry(replace).verdict == stuck)
    }

    @Test(arguments: stuck)
    func anAcceptedReplacementCoversAWholeTagWrite(stuck: Verdict) async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        let add = try await setup.copy.tags.add("x", to: item)
        setup.script.answer(add, with: stuck)
        try await setup.drain()
        #expect(try await setup.copy.items.get(item)?.tags == ["x"])

        _ = try await setup.copy.metadata.replaceTags(of: item, with: ["q"])
        try await setup.drain()
        #expect(try await setup.copy.items.get(item)?.tags == ["q"])

        _ = try await setup.copy.queue.forgetAnswered()
        #expect(try await setup.copy.items.get(item)?.tags == ["q"])
        #expect(try await setup.copy.queue.release(add.id))
        #expect(try await setup.copy.items.get(item)?.tags == ["q", "x"], "a release lays the tag again")
    }

    @Test(arguments: stuck)
    func anAcceptedMoveCoversTheStateOfAStuckOne(stuck: Verdict) async throws {
        let setup = try await Setup()
        let item = try await setup.note()
        let archive = try await setup.copy.items.transition(item, to: .archived)
        setup.script.answer(archive, with: stuck)
        try await setup.drain()
        #expect(try await setup.copy.items.get(item)?.state == .archived)

        _ = try await setup.copy.items.transition(item, to: .active)
        try await setup.drain()

        #expect(try await setup.copy.items.get(item)?.state == .active)
        #expect(try await setup.entry(archive).verdict == stuck)
    }

    @Test(arguments: stuck)
    func anAcceptedEdgeEditCoversTheFieldsItSet(stuck: Verdict) async throws {
        let setup = try await Setup()
        let parent = try await setup.note()
        let child = try await setup.note()
        let edge = try #require(try await setup.copy.edges.create(from: parent, to: child, type: "parent-of").edgeId)
        try await setup.drain()
        let version = try #require(try await setup.copy.edges.from(parent).first).version

        let edit = try #require(
            try await setup.copy.edges.update(edge, EdgeEdit(["note": "B", "n": 1], baseVersion: version)))
        setup.script.answer(edit, with: stuck)
        try await setup.drain()
        #expect(try await setup.copy.edges.from(parent).first?.properties["note"] == "B")

        _ = try #require(try await setup.copy.edges.update(edge, EdgeEdit(["note": "C"], baseVersion: version)))
        try await setup.drain()

        let held = try #require(try await setup.copy.edges.from(parent).first)
        #expect(held.properties["note"] == "C")
        #expect(held.properties["n"] == 1)
        #expect(try await setup.entry(edit).verdict == stuck)
    }
}
#endif
