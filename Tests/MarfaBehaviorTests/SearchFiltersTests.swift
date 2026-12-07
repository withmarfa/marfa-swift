#if DEBUG
import Foundation
import Marfa
import Testing

@Suite(.timeLimit(.minutes(1)))
struct SearchFilterBehavior {
    struct Pair {
        let copy: WorkingCopy
        let early: Item
        let late: Item
    }

    static func pair(_ kind: CopyKind) async throws -> Pair {
        let copy = try await kind.open()
        let early = try await ItemFieldsOffline.note(copy, "marker early") { $0.source = "import" }
        try await Task.sleep(for: .milliseconds(20))
        let late = try await ItemFieldsOffline.note(copy, "marker late")
        return Pair(copy: copy, early: early, late: late)
    }

    static func found(_ copy: WorkingCopy, _ filters: SearchFilters) async throws -> Set<String> {
        Set(try await copy.search("marker", filters: filters).map(\.item.id))
    }

    @Test(arguments: CopyKind.allCases)
    func aSearchNarrowsBySourceExactlyAndAnUnmatchedSourceFindsNothing(kind: CopyKind) async throws {
        let held = try await Self.pair(kind)
        let copy = held.copy
        #expect(try await Self.found(copy, SearchFilters()) == [held.early.id, held.late.id])
        #expect(try await Self.found(copy, SearchFilters(source: "import")) == [held.early.id])
        #expect(try await Self.found(copy, SearchFilters(source: "Import")).isEmpty)
        #expect(try await Self.found(copy, SearchFilters(source: "nothing")).isEmpty)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aSearchTakesTheUpdatedAfterBoundInclusiveAndTheUpdatedBeforeBoundExclusive(kind: CopyKind) async throws {
        let held = try await Self.pair(kind)
        let copy = held.copy
        let (early, late) = (held.early.updatedAt, held.late.updatedAt)
        #expect(try await Self.found(copy, SearchFilters(updatedAfter: late)) == [held.late.id])
        #expect(try await Self.found(copy, SearchFilters(updatedAfter: early)) == [held.early.id, held.late.id])
        #expect(try await Self.found(copy, SearchFilters(updatedBefore: late)) == [held.early.id])
        #expect(try await Self.found(copy, SearchFilters(updatedBefore: early)).isEmpty)
        #expect(
            try await Self.found(copy, SearchFilters(updatedAfter: early, updatedBefore: late))
                == [held.early.id])
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aSearchBesideAChangeTimeAndASourceNarrowsByBoth(kind: CopyKind) async throws {
        let held = try await Self.pair(kind)
        let copy = held.copy
        let both = SearchFilters(source: "import", updatedAfter: held.late.updatedAt)
        #expect(try await Self.found(copy, both).isEmpty)
        let early = SearchFilters(source: "import", updatedAfter: held.early.updatedAt)
        #expect(try await Self.found(copy, early) == [held.early.id])
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aBlankSourceIsRefusedOnASearchAndOnAList(kind: CopyKind) async throws {
        let held = try await Self.pair(kind)
        let copy = held.copy
        for blank in ["", "  ", " , "] {
            await #expect(
                performing: { _ = try await copy.search("marker", filters: SearchFilters(source: blank)) },
                throws: ItemFieldsOffline.refused("validation_error"))
            await #expect(
                performing: { _ = try await copy.items.list(ListFilters(source: blank)) },
                throws: ItemFieldsOffline.refused("validation_error"))
        }
        await copy.close()
    }

    @Test
    func theBoundsReadAndWriteAsDates() {
        var filters = SearchFilters()
        let moment = Date(timeIntervalSince1970: 1_767_225_600)
        filters.updatedAfterDate = moment
        filters.updatedBeforeDate = moment.addingTimeInterval(60)
        #expect(filters.updatedAfter == "2026-01-01T00:00:00.000Z")
        #expect(filters.updatedAfterDate == moment)
        #expect(filters.updatedBeforeDate == moment.addingTimeInterval(60))
    }
}
#endif
