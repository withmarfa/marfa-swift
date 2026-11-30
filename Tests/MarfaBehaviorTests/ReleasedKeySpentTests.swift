#if DEBUG
import Marfa
import MarfaTesting
import Synchronization
import Testing

/// What releasing a write blocked `keySpent` does, as the core does it.
///
/// A key the server answered with `422 idempotency_key_reused`, or with `idempotency_contract_changed` over a kept
/// refusal, applied none of the write, so a release sends the write once more under a fresh key. A real copy has no
/// server, so it can block a write only for the fake's chooser to stand for the server's answer: only the fake can
/// drain the write again.
@Suite(.timeLimit(.minutes(1)))
struct ReleasedKeySpent {
    /// The server's answers that block a write `keySpent`.
    static let codes = ["idempotency_key_reused", "idempotency_contract_changed"]

    static func spent(_ code: String, _ message: String) -> Verdict {
        .blocked(reason: .keySpent, refusal: Refusal(reason: code, code: code, message: message))
    }

    /// Answers the edit from `answers` in order, then as accepted, and keeps each key it was sent under.
    final class Server: Sendable {
        private let edit: String
        private let left: Mutex<[Verdict]>
        private let sent = Mutex<[String]>([])

        init(edit: QueuedWrite, answers: [Verdict]) {
            self.edit = edit.id
            left = Mutex(answers)
        }

        var keys: [String] { sent.withLock { $0 } }

        func answer(_ write: QueuedWrite) -> Verdict? {
            guard write.id == edit else { return .accepted }
            sent.withLock { $0.append(write.idempotencyKey) }
            return left.withLock { $0.isEmpty ? .accepted : $0.removeFirst() }
        }
    }

    /// How a person releases the write.
    enum Release: CaseIterable, CustomTestStringConvertible {
        case byReason
        case byID
        case byIDAndReason

        var testDescription: String {
            switch self {
            case .byReason: "by reason"
            case .byID: "by id"
            case .byIDAndReason: "by id and reason"
            }
        }

        func run(_ write: QueuedWrite, in copy: WorkingCopy) async throws -> UInt64 {
            switch self {
            case .byReason: try await copy.queue.release(reason: .keySpent)
            case .byID: try await copy.queue.release(write.id) ? 1 : 0
            case .byIDAndReason: try await copy.queue.release(write.id, ifBlockedFor: .keySpent) ? 1 : 0
            }
        }
    }

    /// An accepted note and an edit of it queued behind nothing, answered by `answers`.
    static func edited(answers: [Verdict]) async throws -> (
        fake: FakeCopy, item: String, edit: QueuedWrite, server: Server
    ) {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let item = try await ItemsOffline.note("A", in: fake.copy)
        _ = try await fake.copy.queue.drain()
        let version = try #require(try await fake.copy.items.get(item)).version
        let edit = try await fake.copy.items.update(item, Edit(properties: ["title": "B"], baseVersion: version))
        let server = Server(edit: edit, answers: answers)
        fake.verdict = { server.answer($0) }
        return (fake, item, edit, server)
    }

    static func entry(_ write: QueuedWrite, in copy: WorkingCopy) async throws -> QueuedWrite {
        try #require(try await copy.queue.all().first { $0.id == write.id })
    }

    @Test(arguments: CopyKind.allCases)
    func releasingAWriteNothingBlockedChangesNothing(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let item = try await ItemsOffline.note("A", in: copy)
        let edit = try await copy.items.update(item, Edit(properties: ["title": "B"], baseVersion: 0))

        let before = try await copy.queue.all()
        #expect(try await copy.queue.release(ItemID.make(), ifBlockedFor: .keySpent) == false)
        #expect(try await copy.queue.release(edit.id, ifBlockedFor: .keySpent) == false)
        #expect(try await copy.queue.all() == before)
        #expect(try await copy.queue.release(reason: .keySpent) == 0)
        #expect(try await copy.queue.release(edit.id) == false)
        let held = try await Self.entry(edit, in: copy)
        #expect(held.idempotencyKey == edit.idempotencyKey)
        #expect(held.verdict == nil)
        await copy.close()
    }

    @Test func releasingOneWriteChecksItsCurrentReasonAndLeavesItsPeerHeld() async throws {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let copy = fake.copy
        let first = try await copy.items.create(Draft(type: "core.note", properties: ["title": "A", "body": "a"]))
        let second = try await copy.items.create(Draft(type: "core.note", properties: ["title": "B", "body": "b"]))
        fake.verdict = { .blocked(reason: $0.id == first.id ? .credentialRefused : .keySpent) }
        _ = try await copy.queue.drain()
        #expect(try await Self.entry(first, in: copy).verdict == .blocked(reason: .credentialRefused))

        // The next drain retries a credential refusal and the server now reports a spent key.
        fake.verdict = { _ in .blocked(reason: .keySpent) }
        _ = try await copy.queue.drain()
        let held = try await copy.queue.all()
        try #require(held.map(\.id) == [first.id, second.id])
        try #require(held.allSatisfy { $0.verdict == .blocked(reason: .keySpent) })
        #expect(try await copy.queue.release(first.id, ifBlockedFor: .credentialRefused) == false)
        #expect(try await copy.queue.release(ItemID.make(), ifBlockedFor: .keySpent) == false)
        #expect(try await copy.queue.all() == held)

        #expect(try await copy.queue.release(first.id, ifBlockedFor: .keySpent))
        let released = try await Self.entry(first, in: copy)
        #expect(released.verdict == nil)
        #expect(released.idempotencyKey != first.idempotencyKey)
        #expect(try await Self.entry(second, in: copy) == held[1])
        await copy.close()
    }

    @Test(arguments: codes, Release.allCases)
    func aReleasedWriteGoesOnceMoreUnderAFreshKeyAndIsAccepted(code: String, release: Release) async throws {
        let (fake, item, edit, server) = try await Self.edited(answers: [Self.spent(code, "first")])
        let copy = fake.copy

        let first = try await copy.queue.drain()
        #expect(first.answered == 1)
        let blocked = try await Self.entry(edit, in: copy)
        #expect(blocked.verdict == Self.spent(code, "first"))
        #expect(blocked.idempotencyKey == edit.idempotencyKey)
        #expect(server.keys == [edit.idempotencyKey])

        #expect(try await release.run(edit, in: copy) == 1)
        let released = try await Self.entry(edit, in: copy)
        #expect(released.verdict == nil && !released.waiting)
        #expect(released.answer == nil && released.answeredAt == nil && released.refusals == 0)
        #expect(released.idempotencyKey != edit.idempotencyKey, "the spent key went again")
        #expect(try await release.run(edit, in: copy) == 0, "a released write is not blocked any more")

        let second = try await copy.queue.drain()
        #expect(second.answered == 1)
        let sent = try await Self.entry(edit, in: copy)
        #expect(sent.verdict == .accepted)
        #expect(sent.answeredAt != nil)
        #expect(server.keys == [edit.idempotencyKey, released.idempotencyKey])
        #expect(try await copy.items.get(item)?.title == "B")

        let third = try await copy.queue.drain()
        #expect(third.answered == 0)
        #expect(server.keys.count == 2, "an accepted write went a third time")
        await copy.close()
    }

    @Test(arguments: codes, Release.allCases)
    func aFreshKeyTheServerSpentToIsBlockedAgainAndReleasedAgainUnderAnother(code: String, release: Release)
        async throws
    {
        let (fake, item, edit, server) = try await Self.edited(answers: [
            Self.spent(code, "first"), Self.spent(code, "second"),
        ])
        let copy = fake.copy

        _ = try await copy.queue.drain()
        #expect(try await release.run(edit, in: copy) == 1)
        let secondKey = try await Self.entry(edit, in: copy).idempotencyKey
        #expect(secondKey != edit.idempotencyKey)

        let again = try await copy.queue.drain()
        #expect(again.answered == 1)
        let blocked = try await Self.entry(edit, in: copy)
        #expect(blocked.verdict == Self.spent(code, "second"), "the verdict kept the first answer")
        #expect(blocked.idempotencyKey == secondKey)

        #expect(try await release.run(edit, in: copy) == 1)
        let released = try await Self.entry(edit, in: copy)
        #expect(released.verdict == nil && !released.waiting)
        #expect(released.answer == nil && released.answeredAt == nil && released.refusals == 0)
        let thirdKey = released.idempotencyKey
        #expect(![edit.idempotencyKey, secondKey].contains(thirdKey), "a spent key went again")

        let last = try await copy.queue.drain()
        #expect(last.answered == 1)
        #expect(try await Self.entry(edit, in: copy).verdict == .accepted)
        #expect(server.keys == [edit.idempotencyKey, secondKey, thirdKey])
        #expect(try await copy.items.get(item)?.title == "B")
        await copy.close()
    }

    /// The reasons a release spends the key, which also drops the tags a replacement read.
    static let freshKey: [BlockedReason] = [.keySpent, .conflictUnresolved, .ancestorUnavailable]

    @Test(arguments: freshKey)
    func aFreshKeyDropsTheTagsAReplacementRead(reason: BlockedReason) async throws {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let copy = fake.copy
        let item = try await ItemsOffline.note("A", in: copy, tags: ["old"])
        _ = try await copy.queue.drain()
        let replaced = try await copy.metadata.replaceTags(of: item, with: ["new"])
        #expect(replaced.body["read_tags"] == ["old"])
        fake.verdict = { $0.id == replaced.id ? .blocked(reason: reason) : .accepted }
        _ = try await copy.queue.drain()

        #expect(try await copy.queue.release(replaced.id))

        let released = try await Self.entry(replaced, in: copy)
        #expect(released.idempotencyKey != replaced.idempotencyKey)
        #expect(released.body["tags"] == ["new"])
        #expect(released.body["read_tags"] == nil)
        await copy.close()
    }

    @Test func aReleaseThatKeepsTheKeyKeepsTheTagsItRead() async throws {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let copy = fake.copy
        let item = try await ItemsOffline.note("A", in: copy, tags: ["old"])
        _ = try await copy.queue.drain()
        let replaced = try await copy.metadata.replaceTags(of: item, with: ["new"])
        fake.verdict = { $0.id == replaced.id ? .blocked(reason: .failingAlone) : .accepted }
        _ = try await copy.queue.drain()

        #expect(try await copy.queue.release(replaced.id))

        let released = try await Self.entry(replaced, in: copy)
        #expect(released.idempotencyKey == replaced.idempotencyKey)
        #expect(released.body["read_tags"] == ["old"])
        await copy.close()
    }
}
#endif
