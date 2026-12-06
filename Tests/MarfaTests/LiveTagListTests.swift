import Foundation
import MarfaAPI
import Testing

@testable import Marfa

@Suite(
    .serialized,
    .enabled(if: OwnServer.monorepo != nil, "set MARFA_MONOREPO to a marfa checkout whose server is built"),
    .timeLimit(.minutes(5)))
struct LiveTagList {
    @Test func aHydratedCopyListsTheTagsTheServerListsWithArchivedBinnedAndHiddenTypeItemsInTheData() async throws {
        let own = try await OwnServer.boot()
        let api = Client(own.server)
        let suffix = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let hidden = "app.swift\(suffix).entry"
        let title = Components.Schemas.FieldDefinition(_type: .string, required: true)
        _ = try await api.register(
            itemType: .init(fields: .init(additionalProperties: ["title": title]), id: hidden))

        let writer = try await WorkingCopy.open(store: Live.store(), server: own.server)
        _ = try await writer.hydrate(types: ["core.note", hidden], tier: .all)
        func note(_ name: String, _ tags: [String]) async throws -> String {
            try #require(
                try await writer.items.create(
                    Draft(type: "core.note", properties: ["title": .string(name), "body": "b"], tags: tags)
                ).itemId)
        }
        _ = try await note("one", ["shared", "alpha", "Zed"])
        _ = try await note("two", ["shared", "beta"])
        _ = try await note("three", ["shared"])
        let archived = try await note("archived", ["shared", "archived-only"])
        let binned = try await note("binned", ["shared", "binned-only"])
        _ = try await writer.items.create(
            Draft(type: hidden, properties: ["title": "hidden"], tags: ["shared", "hidden-only"]))
        let created = try await writer.queue.drain()
        #expect(created.verdicts.allSatisfy { $0.verdict == .accepted }, "\(created.verdicts)")
        _ = try await writer.items.transition(archived, to: .archived)
        _ = try await writer.items.delete(binned)
        let changed = try await writer.queue.drain()
        #expect(changed.verdicts.allSatisfy { $0.verdict == .accepted }, "\(changed.verdicts)")
        await writer.close()

        let reader = try await WorkingCopy.open(store: Live.store(), server: own.server)
        _ = try await reader.hydrate(types: ["core.note", hidden], tier: .all)
        let held = try await reader.tags.counts()
        let served = try await api.listTags().ok.body.json.data.map { TagCount(tag: $0.tag, count: Int($0.count)) }

        #expect(held.completeness == .complete)
        #expect(!held.rows.isEmpty)
        #expect(held.rows == served, "copy \(held.rows) server \(served)")
        let names = Set(held.rows.map(\.tag))
        #expect(names.isDisjoint(with: ["archived-only", "binned-only", "hidden-only"]))
        await reader.close()
        try await own.end()
    }
}
