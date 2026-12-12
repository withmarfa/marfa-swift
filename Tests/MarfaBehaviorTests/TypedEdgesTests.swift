#if DEBUG
import Foundation
import Marfa
import Testing

@Suite(.timeLimit(.minutes(1)))
struct TypedEdges {
    @Test(arguments: CopyKind.allCases)
    func anItemsEdgesOfSomeTypesPageWithOneLimitAndTotal(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let hub = try await ItemsOffline.note("hub", in: copy)
        let b = try await ItemsOffline.note("b", in: copy)
        let c = try await ItemsOffline.note("c", in: copy)
        let d = try await ItemsOffline.note("d", in: copy)
        var made: [String] = []
        for (to, type) in [(b, "about"), (c, "references"), (d, "about"), (b, "references"), (c, "parent-of")] {
            made.append(try #require(try await copy.edges.create(from: hub, to: to, type: type).edgeId))
        }
        let wanted = [made[0], made[1], made[2], made[3]]
        let types = ["about", "references"]

        let first = try await copy.edges.from(hub, types: types, limit: 3)
        #expect(first.edges.map(\.id) == Array(wanted.prefix(3)))
        #expect(first.total == 4)
        let cursor = try #require(first.nextCursor)
        let last = try await copy.edges.from(hub, types: types, limit: 3, after: cursor)
        #expect(last.edges.map(\.id) == [wanted[3]])
        #expect(last.total == 4)
        #expect(last.nextCursor == nil)

        let all = try await copy.edges.from(hub, types: types)
        #expect(all.edges.map(\.id) == wanted)
        #expect(all.nextCursor == nil)
        let exact = try await copy.edges.from(hub, types: types, limit: 4)
        #expect(exact.edges.map(\.id) == wanted)
        #expect(exact.nextCursor == nil)
        let huge = try await copy.edges.from(hub, types: types, limit: Int.max)
        #expect(huge.edges.map(\.id) == wanted)
        #expect(huge.nextCursor == nil)
        let counted = try await copy.edges.from(hub, types: types, limit: 0)
        #expect(counted.edges.isEmpty)
        #expect(counted.total == 4)
        #expect(counted.nextCursor == nil)
        #expect(try await copy.edges.from(hub, types: ["parent-of"]).edges.map(\.id) == [made[4]])

        let into = try await copy.edges.to(b, types: types, limit: 1)
        #expect(into.edges.map(\.id) == [made[0]])
        #expect(into.total == 2)
        #expect(try await copy.edges.to(b, types: ["parent-of"]).total == 0)

        let invented = try await copy.edges.from(hub, types: types, limit: 1, after: "|")
        #expect(invented.edges.map(\.id) == [wanted[0]])

        for call in [
            { try await copy.edges.from(hub, types: []) },
            { try await copy.edges.to(hub, types: []) },
            { try await copy.edges.from(hub, types: types, after: "not a cursor") },
            { try await copy.edges.from(hub, types: types, limit: -1) },
        ] {
            await #expect {
                _ = try await call()
            } throws: { ItemsOffline.invalid($0) }
        }
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func queuedWritesCanBeReadByIDLeavingOutAnUnknownOne(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let first = try await copy.items.create(Draft(type: "core.note", properties: ["title": "a", "body": "b"]))
        let second = try await copy.items.create(Draft(type: "core.note", properties: ["title": "b", "body": "b"]))
        let third = try await copy.items.create(Draft(type: "core.note", properties: ["title": "c", "body": "b"]))

        let named = try await copy.queue.named([third.id, "absent", first.id])
        #expect(named.map(\.id) == [first.id, third.id])
        let queue = try await copy.queue.all()
        #expect(named == queue.filter { [first.id, third.id].contains($0.id) })
        #expect(try await copy.queue.named([second.id]).map(\.id) == [second.id])
        #expect(try await copy.queue.named(["absent"]).isEmpty)
        #expect(try await copy.queue.named([]).isEmpty)
        await copy.close()
    }
}
#endif
