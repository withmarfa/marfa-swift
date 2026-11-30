#if DEBUG
import Marfa
import MarfaTesting
import Testing

/// How the queue shows a write that is waiting, in flight or held behind the write ahead of it, as the core does.
///
/// The core marks a write it holds behind another `awaiting_dependency`, which a copy shows as no verdict and
/// `waiting` (`queue-and-verdicts/binding-shows-waiting`). A write it has sent and not heard back about keeps no
/// verdict and is not held, so a copy shows it with no verdict and not waiting. A drain first puts what it held, and a
/// write blocked `credential_refused`, back to no verdict. A write behind one with no verdict, or blocked
/// `credential_refused`, is not sent (`queue-and-verdicts/held-behind-ahead`) until that one is answered
/// (`queue-and-verdicts/answer-frees-follower`).
///
/// A copy with no server sends nothing, so only the fake can show a write in flight.
@Suite(.timeLimit(.minutes(1)))
struct FakeInFlight {
    static func entry(_ write: QueuedWrite, in copy: WorkingCopy) async throws -> QueuedWrite {
        try #require(try await copy.queue.all().first { $0.id == write.id })
    }

    @Test(arguments: CopyKind.allCases)
    func aWriteQueuedBehindAnotherShowsNoVerdictAndIsNotWaitingBeforeAnyDrain(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let create = try await copy.items.create(Draft(type: "core.note", properties: ["title": "A", "body": "b"]))
        let id = try #require(create.itemId)
        let edit = try await copy.items.update(id, Edit(properties: ["title": "B"], baseVersion: 0))
        #expect(edit.follows == create.id)
        for write in [create, edit] {
            let shown = try await Self.entry(write, in: copy)
            #expect(shown.verdict == nil && !shown.waiting && shown.answeredAt == nil, "\(write.kind)")
        }
        await copy.close()
    }

    @Test func aWriteADrainOfferedAndLeftUnansweredIsInFlightNotWaiting() async throws {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let copy = fake.copy
        let create = try await copy.items.create(Draft(type: "core.note", properties: ["title": "A", "body": "b"]))
        let id = try #require(create.itemId)
        let edit = try await copy.items.update(id, Edit(properties: ["title": "B"], baseVersion: 0))

        let createID = create.id
        fake.verdict = { _ in nil }
        let first = try await copy.queue.drain()
        #expect(first.undelivered == 1 && first.held == 1)
        let flying = try await Self.entry(create, in: copy)
        #expect(flying.verdict == nil && !flying.waiting)
        let held = try await Self.entry(edit, in: copy)
        #expect(held.verdict == nil && held.waiting)

        fake.verdict = { $0.id == createID ? .accepted : nil }
        let second = try await copy.queue.drain()
        #expect(second.answered == 1 && second.undelivered == 1 && second.held == 0)
        #expect(try await Self.entry(create, in: copy).verdict == .accepted)
        let sent = try await Self.entry(edit, in: copy)
        #expect(sent.verdict == nil && !sent.waiting, "a write the drain sent still showed as held")

        fake.verdict = { _ in .accepted }
        _ = try await copy.queue.drain()
        #expect(try await Self.entry(edit, in: copy).verdict == .accepted)
        await copy.close()
    }

    @Test func aWriteBehindOneBlockedCredentialRefusedWaitsAndGoesOnceThatOneIsAnswered() async throws {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        let copy = fake.copy
        let item = try await ItemsOffline.note("n", in: copy)
        _ = try await copy.queue.drain()
        let version = try #require(try await copy.items.get(item)).version
        let ahead = try await copy.items.update(item, Edit(properties: ["title": "B"], baseVersion: version))
        let behind = try await copy.tags.add("x", to: item)
        #expect(behind.follows == ahead.id && behind.dependsOn.isEmpty)

        let aheadID = ahead.id
        fake.verdict = { $0.id == aheadID ? .blocked(reason: .credentialRefused) : .accepted }
        let refused = try await copy.queue.drain()
        #expect(refused.answered == 1 && refused.held == 1)
        #expect(try await Self.entry(ahead, in: copy).verdict == .blocked(reason: .credentialRefused))
        let held = try await Self.entry(behind, in: copy)
        #expect(held.verdict == nil && held.waiting)

        fake.verdict = { _ in .accepted }
        let freed = try await copy.queue.drain()
        #expect(freed.answered == 2 && freed.held == 0)
        #expect(try await Self.entry(ahead, in: copy).verdict == .accepted)
        #expect(try await Self.entry(behind, in: copy).verdict == .accepted)
        await copy.close()
    }
}
#endif
