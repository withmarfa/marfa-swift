#if DEBUG
import Marfa
import MarfaTesting
import Testing

/// The answer the fake records on a write it takes, shaped as the server's `ItemWithMetadata`.
@Suite(.timeLimit(.minutes(1)))
struct FakeAnswers {
    static func version(of write: QueuedWrite) -> Int64? {
        write.answer?.object?["item"]?.object?["version"]?.integer
    }

    @Test
    func anAcceptedCreateAndEditCarryTheVersionTheRowMovedTo() async throws {
        let fake = try await CopyKind.makeFake()
        let copy = fake.copy
        let created = try await copy.items.create(
            Draft(type: "core.note", properties: ["title": "A", "body": "a"], tier: .feed))
        let id = try #require(created.itemId)
        #expect(created.answer == nil)
        _ = try await copy.queue.drain()
        let afterCreate = try #require(try await copy.queue.all().first { $0.id == created.id })
        let held = try #require(try await copy.items.get(id))

        #expect(Self.version(of: afterCreate) == 1 && held.version == 1)
        let item = try #require(afterCreate.answer?.object?["item"]?.object)
        #expect(item["id"] == .string(id) && item["type"] == "core.note" && item["state"] == "active")
        #expect(item["tier"] == "feed")
        #expect(item["properties"]?.object?["title"] == "A" && item["properties"]?.object?["body"] == "a")
        #expect(afterCreate.answer?.object?["metadata"] == ["item_id": .string(id), "tags": [], "extensions": [:]])

        let edit = try await copy.items.update(id, Edit(properties: ["title": "B"], baseVersion: 1))
        _ = try await copy.queue.drain()
        let afterEdit = try #require(try await copy.queue.all().first { $0.id == edit.id })
        #expect(Self.version(of: afterEdit) == 2)
        #expect(try await copy.items.get(id)?.version == 2)
        let edited = afterEdit.answer?.object?["item"]?.object?["properties"]?.object
        #expect(edited?["title"] == "B" && edited?["body"] == "a")
        await copy.close()
    }

    @Test
    func aMergedEditCarriesTheVersionToo() async throws {
        let fake = try await CopyKind.makeFake()
        let copy = fake.copy
        let id = try await ItemsOffline.note("A", in: copy)
        _ = try await copy.queue.drain()
        fake.verdict = { _ in .merged(fields: []) }
        let edit = try await copy.items.update(id, Edit(properties: ["title": "B"], baseVersion: 1))
        _ = try await copy.queue.drain()

        let answered = try #require(try await copy.queue.all().first { $0.id == edit.id })
        #expect(answered.verdict == .merged(fields: []) && Self.version(of: answered) == 2)
        await copy.close()
    }

    @Test
    func aWriteThatIsNotAnAcceptedOrMergedItemWriteCarriesNoAnswer() async throws {
        let fake = try await CopyKind.makeFake()
        let copy = fake.copy
        let id = try await ItemsOffline.note("A", in: copy)
        _ = try await copy.queue.drain()
        let tag = try await copy.tags.add("x", to: id)
        _ = try await copy.queue.drain()
        fake.verdict = { _ in .refused(Refusal(reason: "no", code: "no")) }
        let refused = try await copy.items.update(id, Edit(properties: ["title": "B"], baseVersion: 1))
        _ = try await copy.queue.drain()

        let queue = try await copy.queue.all()
        #expect(queue.first { $0.id == tag.id }?.verdict == .accepted)
        #expect(queue.first { $0.id == tag.id }?.answer == nil)
        #expect(queue.first { $0.id == refused.id }?.verdict != nil)
        #expect(queue.first { $0.id == refused.id }?.answer == nil)
        await copy.close()
    }
}
#endif
