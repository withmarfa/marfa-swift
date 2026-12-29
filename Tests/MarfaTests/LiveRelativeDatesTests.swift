import Foundation
import MarfaAPI
import MarfaTestSupport
import Testing

@testable import Marfa

extension LiveWorkingCopies {
    @Suite(
        .enabled(if: Live.server != nil, "set MARFA_API_URL and MARFA_API_KEY to run against a server"),
        .timeLimit(.minutes(2)))
    struct LiveRelativeDates {
        @MainActor @Test func aViewAndTheServerCountFromTodayInTheZoneTheyAreGiven() async throws {
            let server = try #require(Live.server)
            let copy = try await WorkingCopy.open(store: Live.store(), server: server)
            _ = try await copy.hydrate(types: ["*", "system.view"], tier: .all)
            let id = try await RelativeDateReads.due(
                try RelativeDateReads.day(in: RelativeDateReads.ahead), in: copy)
            let drained = try await copy.queue.drain()
            #expect(drained.verdicts.allSatisfy { $0.verdict == .accepted }, "\(drained.verdicts)")
            let view = try await Live.writeView([
                "title": "Due", "query": ["types": ["core.task"], "filter": .string(RelativeDateReads.recent)],
            ])
            _ = try await copy.catchUp()
            do {
                for (zone, holds) in [(RelativeDateReads.ahead, true), (RelativeDateReads.behind, false)] {
                    #expect(try await copy.items.list(inView: view, timeZone: zone).contains { $0.id == id } == holds)
                    let hits = try await copy.search("rent", inView: view, limit: 100, timeZone: zone)
                    #expect(hits.contains { $0.item.id == id } == holds)
                    let held = try await copy.items.groups(inView: view, timeZone: zone).rows.map(\.count)
                    #expect(try await server.groups(ofView: view, timeZone: zone).map(\.count) == held)
                    let filters = ListFilters(
                        types: ["core.task"], filter: RelativeDateReads.recent, timeZone: zone)
                    #expect(try await server.listItems(filters).items.contains { $0.id == id } == holds)
                    let changes = try #require(try await copy.items.viewChangesAt(view, timeZone: zone))
                    #expect(changes > .now - 60)
                }
                _ = try await server.listItems(ListFilters(filter: RelativeDateReads.recent))
                _ = try await server.previewBulkAction(
                    .transition(to: .archived), matching: BulkFilter(expression: RelativeDateReads.recent))
                let file = TestRun.folder.appending(path: "due-\(UUID()).csv")
                let exported = try await server.exportItems(
                    .view(view), to: file, options: ExportOptions(timeZone: RelativeDateReads.ahead))
                #expect(exported.records >= 1)
                _ = try await server.exportItems(.view(view, type: "core.task"), to: file)

                let query = LiveQuery(copy, reading: .list(inView: view, timeZone: RelativeDateReads.ahead))
                try await eventually("the view shows the item") { query.value.contains { $0.id == id } }
                try await Live.deleteView(view)
                _ = try await copy.catchUp()
                try await eventually("a deleted view fails its read") { query.error != nil && !query.isLoading }
            } catch {
                try? await Live.deleteView(view)
                await copy.close()
                throw error
            }
            await copy.close()
        }
    }
}
