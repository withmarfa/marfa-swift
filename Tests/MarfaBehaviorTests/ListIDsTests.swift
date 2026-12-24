#if DEBUG
import Foundation
import Marfa
import Testing

@Suite(.timeLimit(.minutes(1)))
struct ListIDs {
    @Test(arguments: CopyKind.allCases)
    func theIDsComeInTheOrderListAnswersForEverySortAndPage(kind: CopyKind) async throws {
        let copy = try await kind.open()
        var made: [String] = []
        for index in 0..<6 {
            made.append(
                try await ItemsOffline.note(
                    "n\(index)", in: copy, at: "2026-03-0\(6 - index)T00:00:00Z"))
        }
        let sorts: [Sort?] = [
            nil, Sort(field: .createdAt, direction: .ascending), Sort(field: .updatedAt, direction: .descending),
            Sort(field: .occurredAt, direction: .ascending),
            Sort(field: .property(name: "title"), direction: .ascending),
        ]
        let pages = [ListFilters(), ListFilters(limit: 2, offset: 1), ListFilters(limit: 3, offset: 5)]
        for sort in sorts {
            for filters in pages {
                let listed = try await copy.items.list(filters, sort: sort)
                let ids = try await copy.items.listIDs(filters, sort: sort)
                #expect(ids.rows == listed.map(\.id))
                #expect(ids.completeness == .complete)
            }
        }
        #expect(Set(try await copy.items.listIDs().rows) == Set(made))
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aListThatSelectsNothingIsEmptyAndComplete(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let empty = try await copy.items.listIDs()
        #expect(empty.rows.isEmpty && empty.completeness == .complete)
        _ = try await ItemsOffline.note("n", in: copy)
        #expect(try await copy.items.listIDs(ListFilters(tags: ["absent"])).rows.isEmpty)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aListTheCopyRefusesIsRefusedHere(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await ItemsOffline.note("n", in: copy)
        let sort = Sort(field: .property(name: "Bad Name"), direction: .ascending)
        await #expect(throws: MarfaError.self) { try await copy.items.list(sort: sort) }
        await #expect(throws: MarfaError.self) { try await copy.items.listIDs(sort: sort) }
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func theBinHoldsItsOwnItemsAndAnArchivedItemListsOnlyWhenAsked(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let kept = try await ItemsOffline.note("kept", in: copy)
        let binned = try await ItemsOffline.note("binned", in: copy)
        let archived = try await ItemsOffline.note("archived", in: copy)
        _ = try await copy.items.delete(binned)
        _ = try await copy.items.transition(archived, to: .archived)

        #expect(try await copy.items.listIDs().rows == [kept])
        #expect(try await copy.items.listIDs(ListFilters(states: [.trashed])).rows == [binned])
        #expect(Set(try await copy.items.listIDs(ListFilters(allStates: true)).rows) == [kept, binned, archived])
        await copy.close()
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ListIDsAmong {
    @Test(arguments: CopyKind.allCases)
    func theItemsNamedComeInTheOrderOfTheListAndNoOther(kind: CopyKind) async throws {
        let copy = try await kind.open()
        var made: [String] = []
        for index in 0..<6 {
            made.append(
                try await ItemsOffline.note(
                    "n\(index)", in: copy, tags: index == 5 ? [] : ["keep"], at: "2026-03-0\(6 - index)T00:00:00Z"))
        }
        _ = try await copy.items.delete(made[4])
        let named = [made[5], made[0], made[4], "absent", made[3], made[0]]
        let filters = ListFilters(tags: ["keep"])
        for sort in [nil, Sort(field: .occurredAt, direction: .ascending)] {
            let listed = try await copy.items.listIDs(among: named, filters, sort: sort)
            let ids = try await copy.items.listIDs(filters, sort: sort).rows
            #expect(listed == ListedAmong(ids: ids.filter([made[0], made[3]].contains)))
        }
        #expect(try await copy.items.listIDs(among: []) == ListedAmong(ids: []))
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aListWhereOneItemCanMoveAnotherSaysToReadEverything(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let parent = try await ItemsOffline.note("parent", in: copy)
        let child = try await ItemsOffline.note("child", in: copy)
        _ = try await copy.edges.create(from: parent, to: child, type: "parent-of")
        func everything(_ id: String, _ filters: ListFilters) async throws -> Bool {
            try await copy.items.listIDs(among: [id], filters).everything
        }

        #expect(try await everything(parent, ListFilters(beneath: parent)))
        #expect(try await !everything(child, ListFilters(beneath: parent)))
        #expect(try await !everything(parent, ListFilters()))
        #expect(try await everything(child, ListFilters(limit: 5)))
        #expect(try await everything(child, ListFilters(offset: 1)))
        await copy.close()
    }

    @Test func aFilterThatNamesPartSaysToReadEverythingForAnItemThatHoldsOne() async throws {
        let copy = try await CopyKind.real.open()
        let host = try await ItemsOffline.note("host", in: copy)
        let part = try await ItemsOffline.note("part", in: copy)
        _ = try await copy.edges.create(from: part, to: host, type: "attached-to")
        let filters = ListFilters(filter: "part eq false")
        #expect(try await copy.items.listIDs(among: [host], filters) == ListedAmong(ids: [host], everything: true))
        #expect(try await copy.items.listIDs(among: [part], filters) == ListedAmong(ids: []))
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func moreThanAThousandIDsAndAListTheCopyRefusesAreRefused(kind: CopyKind) async throws {
        let copy = try await kind.open()
        #expect(try await copy.items.listIDs(among: Array(repeating: "absent", count: 1_000)).ids.isEmpty)
        await #expect {
            try await copy.items.listIDs(among: Array(repeating: "absent", count: 1_001))
        } throws: { error in
            if case .validation(let code, _, _, _)? = error as? MarfaError { code == "validation_error" } else { false }
        }
        let sort = Sort(field: .property(name: "Bad Name"), direction: .ascending)
        await #expect(throws: MarfaError.self) { try await copy.items.listIDs(among: [], sort: sort) }
        await copy.close()
    }
}

@Suite(.timeLimit(.minutes(1)))
struct TagCounts {
    @Test(arguments: CopyKind.allCases)
    func tagsCountActiveItemsMostCarriedFirstThenByTagInByteOrder(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await ItemsOffline.note("a", in: copy, tags: ["x", "y", "Zed"])
        _ = try await ItemsOffline.note("b", in: copy, tags: ["x", "alpha", "é"])
        _ = try await ItemsOffline.note("c", in: copy, tags: ["x", "y"])
        _ = try await ItemsOffline.note("d", in: copy)

        let counted = try await copy.tags.counts()
        #expect(
            counted.rows == [
                TagCount(tag: "x", count: 3), TagCount(tag: "y", count: 2), TagCount(tag: "Zed", count: 1),
                TagCount(tag: "alpha", count: 1), TagCount(tag: "é", count: 1),
            ])
        #expect(counted.completeness == .complete)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func anArchivedOrBinnedItemsTagsAreNotCounted(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await ItemsOffline.note("kept", in: copy, tags: ["x"])
        let archived = try await ItemsOffline.note("archived", in: copy, tags: ["x", "archived-only"])
        let binned = try await ItemsOffline.note("binned", in: copy, tags: ["x", "binned-only"])
        _ = try await copy.items.transition(archived, to: .archived)
        _ = try await copy.items.delete(binned)

        #expect(try await copy.tags.counts().rows == [TagCount(tag: "x", count: 1)])
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func theCountsFollowTagWrites(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let a = try await ItemsOffline.note("a", in: copy, tags: ["x"])
        _ = try await ItemsOffline.note("b", in: copy, tags: ["x"])
        _ = try await copy.tags.add("y", to: a)
        #expect(try await copy.tags.counts().rows == [TagCount(tag: "x", count: 2), TagCount(tag: "y", count: 1)])
        _ = try await copy.tags.remove("x", from: a)
        #expect(try await copy.tags.counts().rows == [TagCount(tag: "x", count: 1), TagCount(tag: "y", count: 1)])
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aCopyWithNoTagsListsNone(kind: CopyKind) async throws {
        let copy = try await kind.open()
        #expect(try await copy.tags.counts().rows.isEmpty)
        _ = try await ItemsOffline.note("bare", in: copy)
        let counted = try await copy.tags.counts()
        #expect(counted.rows.isEmpty && counted.completeness == .complete)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aHiddenTypesTagsAreNotCounted(kind: CopyKind) async throws {
        let copy = try await kind.open(declaring: [PropertyValuesOffline.entry])
        _ = try await ItemsOffline.note("n", in: copy, tags: ["x"])
        _ = try await copy.items.create(Draft(type: "app.test.entry", properties: [:], tags: ["x", "hidden-only"]))
        #expect(try await copy.tags.counts().rows == [TagCount(tag: "x", count: 1)])
        await copy.close()
    }
}
#endif
