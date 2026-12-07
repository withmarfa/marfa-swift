#if DEBUG
import Foundation
import Marfa
import MarfaTesting
import Testing

@Suite(.timeLimit(.minutes(1)))
struct LastActivitySort {
    @Test(arguments: CopyKind.allCases)
    func aListSortedByLastActivityGoesByTheLatestWriteAndAnEditMovesAnItemToTheFront(kind: CopyKind) async throws {
        let copy = try await kind.open()
        var made: [String] = []
        for index in 0..<3 {
            made.append(try await ItemsOffline.note("n\(index)", in: copy))
            try await Task.sleep(for: .milliseconds(20))
        }
        let descending = Sort(field: .lastActivityAt, direction: .descending)
        let ascending = Sort(field: .lastActivityAt, direction: .ascending)
        #expect(try await copy.items.list(ListFilters(), sort: descending).map(\.id) == made.reversed())
        #expect(try await copy.items.list(ListFilters(), sort: ascending).map(\.id) == made)

        let first = try #require(try await copy.items.get(made[0]))
        _ = try await copy.items.update(first.id, Edit(properties: ["title": "edited"], baseVersion: first.version))
        let edited = [made[1], made[2], made[0]]
        let afterEdit = try await copy.items.list(ListFilters(), sort: ascending)
        #expect(afterEdit.map(\.id) == edited)

        // The real copy has no server, so its drain cannot start and every write stays queued; the fake's server
        // accepts them. Either way an item keeps the time of its latest write, so the order must not move.
        switch kind {
        case .fake:
            let report = try await copy.queue.drain()
            #expect(!report.verdicts.isEmpty && report.verdicts.allSatisfy { $0.verdict == .accepted })
        case .real:
            await #expect(throws: (any Error).self) { try await copy.queue.drain() }
            #expect(try await copy.queue.all().count == 4)
        }
        #expect(try await copy.items.list(ListFilters(), sort: ascending).map(\.id) == edited)
        #expect(try await copy.items.list(ListFilters(), sort: descending).map(\.id) == edited.reversed())
        let kept = try #require(try await copy.items.get(made[0]))
        #expect(kept.lastActivityAt > kept.createdAt && kept.lastActivityAt >= kept.updatedAt)
        for sort in [descending, ascending] {
            let listed = try await copy.items.list(ListFilters(limit: 2, offset: 1), sort: sort).map(\.id)
            #expect(listed.count == 2)
            #expect(try await copy.items.listIDs(ListFilters(limit: 2, offset: 1), sort: sort).rows == listed)
        }
        await copy.close()
    }

    @Test func aListSortedByLastActivityOrdersItemsWhoseRowsChangedAfterTheirLastWrite() async throws {
        func note(_ number: Int, written: String, active: String) -> Item {
            Item(
                id: "01a1500d-78bd-73f0-8c55-2a4160c5ff0\(number)", type: "core.note",
                properties: ["title": .string("n\(number)")], state: .active, tier: .library, version: 1,
                schemaVersion: 1, source: "app", sourceId: nil, occurredAt: written, createdAt: written,
                updatedAt: written, lastActivityAt: active, tags: [], title: "n\(number)", body: nil)
        }
        let neverChanged = note(1, written: "2026-09-03T10:00:00.000Z", active: "2026-09-03T10:00:00.000Z")
        let rowsChangedLast = note(2, written: "2026-09-01T10:00:00.000Z", active: "2026-09-05T10:00:00.000Z")
        let rowsChangedFirst = note(3, written: "2026-09-02T10:00:00.000Z", active: "2026-09-02T12:00:00.000Z")
        let tiedLow = note(4, written: "2026-09-01T00:00:00.000Z", active: "2026-09-04T10:00:00.000Z")
        let tiedHigh = note(5, written: "2026-09-01T00:00:00.000Z", active: "2026-09-04T10:00:00.000Z")
        let fake = WorkingCopy.fake(items: [neverChanged, rowsChangedLast, rowsChangedFirst, tiedLow, tiedHigh])

        let byLastActivity = try await fake.copy.items.list(
            ListFilters(), sort: Sort(field: .lastActivityAt, direction: .descending))
        #expect(
            byLastActivity.map(\.id)
                == [rowsChangedLast.id, tiedHigh.id, tiedLow.id, neverChanged.id, rowsChangedFirst.id])
        let ascending = try await fake.copy.items.list(
            ListFilters(), sort: Sort(field: .lastActivityAt, direction: .ascending))
        #expect(
            ascending.map(\.id)
                == [rowsChangedFirst.id, neverChanged.id, tiedLow.id, tiedHigh.id, rowsChangedLast.id])
        let byUpdate = try await fake.copy.items.list(
            ListFilters(), sort: Sort(field: .updatedAt, direction: .descending))
        #expect(
            byUpdate.map(\.id)
                == [neverChanged.id, rowsChangedFirst.id, rowsChangedLast.id, tiedHigh.id, tiedLow.id])
        #expect(byLastActivity.first?.lastActivityAt == "2026-09-05T10:00:00.000Z")
        await fake.copy.close()
    }
}
#endif
