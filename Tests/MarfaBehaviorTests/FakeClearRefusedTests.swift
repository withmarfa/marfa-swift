#if DEBUG
import Marfa
import MarfaTesting
import Synchronization
import Testing

/// What clearing the answered writes does with a write the server refused, as the core does it
/// (`queue-and-verdicts/clear-answered`, `clear-keeps-content`).
///
/// A refusal is kept by the kind of the write, never by what its body holds: a tag write carries no content even
/// though its body names the tag. A real copy is refused a write only by a server, so the fake alone runs these.
@Suite(.timeLimit(.minutes(1)))
struct FakeClearRefused {
    static let refusal = Verdict.refused(Refusal(reason: "no", code: "no"))

    /// A fake that refuses each write whose kind `refusing` names, and accepts the rest.
    static func fake(refusing kinds: Set<WriteKind>) async throws -> FakeCopy {
        let fake = try await CopyKind.makeFake()
        fake.verdict = { write in kinds.contains(write.kind) ? refusal : .accepted }
        return fake
    }

    @Test(arguments: [true, false])
    func aSentRefusedTagWriteIsClearedWithTheAnsweredWrites(add: Bool) async throws {
        let kind: WriteKind = add ? .addTag : .removeTag
        let fake = try await Self.fake(refusing: [kind])
        let copy = fake.copy
        let item = try await ItemsOffline.note("A", in: copy, tags: ["x"])
        _ = try await copy.queue.drain()
        let tag =
            add ? try await copy.tags.add("y", to: item) : try await copy.tags.remove("x", from: item)
        _ = try await copy.queue.drain()
        let refused = try #require(try await copy.queue.all().first { $0.id == tag.id })
        #expect(refused.kind == kind && refused.verdict == Self.refusal)

        #expect(try await copy.queue.forgetAnswered() == 3)

        #expect(try await copy.queue.all().isEmpty)
        await copy.close()
    }

    /// An edge from `item` to a second item, taken by the server, then edited.
    static func editedEdge(of item: String, in copy: WorkingCopy) async throws -> QueuedWrite {
        let child = try await ItemsOffline.note("B", in: copy)
        let edge = try #require(try await copy.edges.create(from: item, to: child, type: "parent-of").edgeId)
        _ = try await copy.queue.drain()
        let held = try #require(try await copy.edges.from(item).first { $0.id == edge })
        return try #require(try await copy.edges.update(edge, EdgeEdit(["note": "x"], baseVersion: held.version)))
    }

    /// The kind `writeRows` is not here, because the fake cannot queue it.
    @Test(arguments: [
        WriteKind.updateItem, .replaceTags, .writeExtension, .createEdge, .updateEdge,
    ])
    func aSentRefusedWriteThatCarriedContentIsKept(kind: WriteKind) async throws {
        let fake = try await Self.fake(refusing: [kind])
        let copy = fake.copy
        let item = try await ItemsOffline.note("A", in: copy)
        _ = try await copy.queue.drain()
        let version = try #require(try await copy.items.get(item)).version
        let write: QueuedWrite =
            switch kind {
            case .updateItem:
                try await copy.items.update(item, Edit(properties: ["title": "B"], baseVersion: version))
            case .replaceTags: try await copy.metadata.replaceTags(of: item, with: ["x"])
            case .createEdge:
                try await copy.edges.create(
                    from: item, to: try await ItemsOffline.note("B", in: copy), type: "parent-of")
            case .updateEdge:
                try await Self.editedEdge(of: item, in: copy)
            default: try await copy.extensions.write("app.test.demo", ["a": 1], on: item)
            }
        _ = try await copy.queue.drain()

        _ = try await copy.queue.forgetAnswered()
        #expect(try await copy.queue.takeAnswered().isEmpty)

        #expect(try await copy.queue.all().map(\.id) == [write.id])
        #expect(try await copy.queue.discard(write.id))
        await copy.close()
    }

    @Test
    func aRefusedCreateIsKeptAndSoIsTheTagRefusedUnsentBehindItUntilTheCreateLeaves() async throws {
        let fake = try await Self.fake(refusing: [.createItem])
        let copy = fake.copy
        let create = try await copy.items.create(
            Draft(type: "core.note", properties: ["title": "A", "body": "b"], tags: ["x"], tier: .feed))
        _ = try await copy.queue.drain()
        let queued = try await copy.queue.all()
        let tag = try #require(queued.first { $0.kind == .addTag })
        #expect(tag.verdict != nil && tag.dependsOn == [create.id])

        // The create is still queued, so a release could send the tag.
        #expect(try await copy.queue.forgetAnswered() == 0)
        #expect(try await copy.queue.all().count == 2)

        #expect(try await copy.queue.discard(create.id))
        #expect(try await copy.queue.forgetAnswered() == 1)
        #expect(try await copy.queue.all().isEmpty)
        await copy.close()
    }
}
#endif
