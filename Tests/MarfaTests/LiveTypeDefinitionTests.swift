import Foundation
import Testing

@testable import Marfa
@testable import MarfaAPI

extension LiveWorkingCopies {
    @Suite(
        .enabled(if: Live.server != nil, "set MARFA_API_URL and MARFA_API_KEY to run against a server"),
        .timeLimit(.minutes(2)))
    struct LiveTypeDefinition {
        private static func definition(_ json: String) throws -> Components.Schemas.TypeDefinitionInput {
            try JSONDecoder().decode(Components.Schemas.TypeDefinitionInput.self, from: Data(json.utf8))
        }

        private static func listed(_ id: String, _ server: Server) async throws -> JSONObject {
            let page = try JSONValue(
                json: String(decoding: try await server.send("GET", "/types", timeout: .seconds(20)), as: UTF8.self))
            return try #require(page.object?["data"]?.array?.compactMap(\.object).first { $0["id"]?.string == id })
        }

        @Test func changingOneFieldLabelThroughTheReadChangesOnlyThatLabelAndTheRevision() async throws {
            let server = try #require(Live.server)
            let api = Client(server)
            let suffix = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            let parent = "user.swift\(suffix).reading"
            let child = "user.swift\(suffix).essay"
            _ = try await api.register(
                itemType: Self.definition(
                    """
                    {"id":"\(parent)","label":"Reading","plural":"Readings","description":"Something read.",
                     "guidance":"Use it for anything read.","roles":["container"],"link_field":"link",
                     "fields":{
                       "title":{"type":"string","required":true,"label":"Title","description":"What it is called."},
                       "link":{"type":"string"},
                       "notes":{"type":"string","description":"Free text."},
                       "stage":{"type":"status","status_values":[
                         {"value":"todo","group":"not_started","description":"Not begun."},
                         {"value":"reading","group":"in_progress"},{"value":"done","group":"completed"}]},
                       "people":{"type":"array","items_type":"object","items_fields":{
                         "name":{"type":"string","label":"Name"},"email":{"type":"email"}}}},
                     "tables":{"steps":{"columns":{
                       "count":{"type":"integer","adds_up":"sum","label":"Count"},"note":{"type":"string"},
                       "day":{"type":"date"},"at":{"type":"datetime"}}}},
                     "version_policy":{"recent_days":7,"max_versions":100},
                     "merge_policy":{"fields":{"notes":"keep_both_copies"}},
                     "retention_policy":{"feed_days":30},
                     "display_hints":{"title_field":"title","body_field":"notes","name_from_body":false,
                       "icon":"lucide:book"}}
                    """))
            _ = try await api.register(
                itemType: Self.definition(
                    """
                    {"id":"\(child)","parent":"\(parent)","label":"Essay","description":"A long reading.",
                     "fields":{"title":{"type":"string","required":true,"label":"Headline"},
                       "topic":{"type":"string","label":"Topic"}},
                     "version_policy":{"max_versions":5},"merge_policy":{"default":"last_writer_wins"},
                     "retention_policy":{"feed_days":null}}
                    """))
            do {
                let before = try await Self.listed(child, server)
                let read = try await server.definition(ofItemType: child)
                #expect(read.roles == nil, "the role the type inherits is not one it declares")
                #expect(read.fields.additionalProperties.keys.sorted() == ["title", "topic"])
                #expect(read.tables == nil && read.linkField == nil)
                #expect(read.retentionPolicy?.feedDays == .null)

                let unchanged = try await api.replace(itemType: child, with: read)
                #expect(
                    unchanged.value2.revision == read.revision, "a replacement that changes nothing changes nothing")
                let unchangedEntry = try await Self.listed(child, server)
                #expect(JSONValue.object(unchangedEntry).holds(.object(before)))

                var edited = read
                edited.fields.additionalProperties["topic"]?.label = "Subject"
                let replaced = try await api.replace(itemType: child, with: edited)
                #expect(replaced.value2.revision != read.revision)
                var expected = before
                var fields = try #require(expected["fields"]?.object)
                var topic = try #require(fields["topic"]?.object)
                topic["label"] = "Subject"
                fields["topic"] = .object(topic)
                expected["fields"] = .object(fields)
                var after = try await Self.listed(child, server)
                #expect(after["revision"]?.string == replaced.value2.revision)
                after["revision"] = before["revision"]
                #expect(JSONValue.object(after).holds(.object(expected)))

                let stale = await #expect(throws: MarfaError.self) {
                    try await api.replace(itemType: child, with: read)
                }
                guard case .versionConflict? = stale else {
                    Issue.record("\(String(describing: stale))")
                    return
                }

                let again = try await server.definition(ofItemType: parent)
                #expect(again.roles == ["container"] && again.tables?.additionalProperties.keys.sorted() == ["steps"])
                #expect(again.linkField == "link" && again.plural == "Readings")
            } catch {
                try await Self.remove([child, parent], server, api)
                throw error
            }
            try await Self.remove([child, parent], server, api)
        }

        @Test func everyTypeAFreshServerShipsReadsWithoutARefusal() async throws {
            let server = try #require(Live.server)
            let page = try JSONValue(
                json: String(decoding: try await server.send("GET", "/types", timeout: .seconds(20)), as: UTF8.self))
            let ids = (page.object?["data"]?.array ?? []).compactMap { $0.object?["id"]?.string }
            #expect(ids.contains("core.note"))
            var refused: [String] = []
            for id in ids {
                do {
                    let read = try await server.definition(ofItemType: id)
                    #expect(read.revision != nil && read.id == id)
                } catch {
                    refused.append("\(id): \(error)")
                }
            }
            #expect(refused.isEmpty, "\(refused)")
        }

        private static func remove(_ ids: [String], _ server: Server, _ api: Client) async throws {
            for id in ids {
                try await api.delete(itemType: id, revision: server.definition(ofItemType: id).revision)
            }
        }
    }
}
