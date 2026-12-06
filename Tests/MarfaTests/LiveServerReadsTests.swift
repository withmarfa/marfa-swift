import Foundation
import Testing

@testable import Marfa

extension LiveWorkingCopies {
    @Suite(
        .enabled(if: Live.server != nil, "set MARFA_API_URL and MARFA_API_KEY to run against a server"),
        .timeLimit(.minutes(2)))
    struct LiveServerReads {
        private func notes(_ count: Int, tag: String, word: String) async throws -> [String] {
            let copy = try await Live.hydrated()
            var ids: [String] = []
            for index in 0..<count {
                ids.append(
                    try #require(
                        try await copy.items.create(Live.note("\(word) \(index)", tags: [tag])).itemId))
            }
            let drained = try await copy.queue.drain()
            #expect(drained.verdicts.allSatisfy { $0.verdict == .accepted }, "\(drained.verdicts)")
            await copy.close()
            return ids
        }

        @Test func aListPagesByCursorAndAnswersItemsWithTheirTags() async throws {
            let server = try #require(Live.server)
            let tag = "reads-\(UUID().uuidString.prefix(8).lowercased())"
            let ids = try await notes(3, tag: tag, word: "listed")

            let filters = ListFilters(types: ["core.note"], tags: [tag], limit: 2)
            let first = try await server.listItems(filters, sort: Sort(field: .createdAt, direction: .ascending))
            #expect(first.items.count == 2)
            let cursor = try #require(first.next, "a page of two of three had no cursor")
            let second = try await server.listItems(
                filters, sort: Sort(field: .createdAt, direction: .ascending), after: cursor)
            #expect(second.items.count == 1 && second.next == nil)

            let seen = (first.items + second.items).map(\.id)
            #expect(seen == ids, "the pages did not follow creation order")
            for item in first.items + second.items {
                #expect(item.tags == [tag] && item.type == "core.note" && item.state == .active)
                #expect(item.tier == .feed && item.source != nil)
            }
        }

        @Test func aSortDescendingReversesThePage() async throws {
            let server = try #require(Live.server)
            let tag = "reads-\(UUID().uuidString.prefix(8).lowercased())"
            let ids = try await notes(2, tag: tag, word: "ordered")
            let page = try await server.listItems(
                ListFilters(tags: [tag]), sort: Sort(field: .createdAt, direction: .descending))
            #expect(page.items.map(\.id) == ids.reversed())
        }

        @Test func aSearchFindsTheItemWithAnExcerpt() async throws {
            let server = try #require(Live.server)
            let tag = "reads-\(UUID().uuidString.prefix(8).lowercased())"
            let word = "zorblax\(UUID().uuidString.prefix(6).lowercased())"
            let ids = try await notes(1, tag: tag, word: word)
            var hits: [SearchHit] = []
            for _ in 0..<20 where hits.isEmpty {
                hits = try await server.searchItems(word, filters: SearchFilters(tags: [tag])).hits
                if hits.isEmpty { try await Task.sleep(for: .milliseconds(250)) }
            }
            let hit = try #require(hits.first, "the search never found the item")
            #expect(hit.item.id == ids[0] && hit.item.tags == [tag])
            #expect(hit.snippet.contains(word), "\(hit.snippet)")
        }

        @Test func hiddenTypesAppearOnlyWhenAskedFor() async throws {
            let server = try #require(Live.server)
            let vendor = "app.reads\(UUID().uuidString.prefix(8).lowercased())"
            try await Live.writeDefinition(
                ["id": "\(vendor).note", "fields": ["title": ["type": "string"]]], at: "types")
            var request = URLRequest(url: server.url.appending(path: "items"))
            request.httpMethod = "POST"
            request.setValue("Bearer \(server.key)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "type": "\(vendor).note", "properties": ["title": "hidden"],
            ])
            let (body, response) = try await URLSession.shared.data(for: request)
            try #require((response as? HTTPURLResponse)?.statusCode == 201, "\(String(decoding: body, as: UTF8.self))")

            let named = ListFilters(types: ["\(vendor).note"])
            let shown = try await server.listItems(named)
            #expect(shown.items.count == 1, "a type named outright is not hidden")
            let wild = ListFilters(types: ["app.*"], limit: 500)
            let without = try await server.listItems(ListFilters(limit: 500))
            #expect(!without.items.contains { $0.type.hasPrefix("app.") }, "a hidden type appeared unasked")
            let with = try await server.listItems(wild, includeHidden: true)
            #expect(with.items.contains { $0.type == "\(vendor).note" })
            #expect(with.items.allSatisfy { $0.type.hasPrefix("app.") })
        }

        @Test func aRefusedFilterIsTheServersAnswerNotACrash() async throws {
            let server = try #require(Live.server)
            do {
                _ = try await server.listItems(ListFilters(filter: "this is not a filter ((("))
                Issue.record("a nonsense filter was answered")
            } catch let error as MarfaError {
                guard case .validation = error else { throw error }
            }
            do {
                _ = try await server.listItems(after: "not-a-cursor")
                Issue.record("a nonsense cursor was answered")
            } catch let error as MarfaError {
                guard case .validation = error else { throw error }
            }
        }
    }
}
