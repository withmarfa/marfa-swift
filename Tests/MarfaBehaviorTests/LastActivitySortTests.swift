#if DEBUG
import Foundation
import Marfa
import MarfaTesting
import Testing

@Suite(.timeLimit(.minutes(1)))
struct LastActivitySort {
    @Test(arguments: CopyKind.allCases)
    func aListSortedByLastActivityGoesByThatTimeAndBreaksATieByIDInTheSortsDirection(kind: CopyKind) async throws {
        let copy = try await kind.open()
        var early: [String] = []
        for index in 0..<3 {
            early.append(try await ItemsOffline.note("e\(index)", in: copy, at: "2026-03-01T00:00:00Z"))
        }
        let late = try await ItemsOffline.note("late", in: copy, at: "2026-03-02T00:00:00Z")
        let middle = try await ItemsOffline.note("middle", in: copy, at: "2026-03-01T12:00:00Z")

        let descending = Sort(field: .lastActivityAt, direction: .descending)
        let ascending = Sort(field: .lastActivityAt, direction: .ascending)
        #expect(
            try await copy.items.list(ListFilters(), sort: descending).map(\.id)
                == [late, middle] + early.sorted(by: >))
        #expect(
            try await copy.items.list(ListFilters(), sort: ascending).map(\.id)
                == early.sorted() + [middle, late])
        for sort in [descending, ascending] {
            let listed = try await copy.items.list(ListFilters(limit: 3, offset: 1), sort: sort).map(\.id)
            #expect(try await copy.items.listIDs(ListFilters(limit: 3, offset: 1), sort: sort).rows == listed)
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
        let fake = WorkingCopy.fake(items: [neverChanged, rowsChangedLast, rowsChangedFirst])

        let byLastActivity = try await fake.copy.items.list(
            ListFilters(), sort: Sort(field: .lastActivityAt, direction: .descending))
        #expect(byLastActivity.map(\.id) == [rowsChangedLast.id, neverChanged.id, rowsChangedFirst.id])
        let byUpdate = try await fake.copy.items.list(
            ListFilters(), sort: Sort(field: .updatedAt, direction: .descending))
        #expect(byUpdate.map(\.id) == [neverChanged.id, rowsChangedFirst.id, rowsChangedLast.id])
        #expect(byLastActivity.first?.lastActivityAt == "2026-09-05T10:00:00.000Z")
        await fake.copy.close()
    }
}
#endif
