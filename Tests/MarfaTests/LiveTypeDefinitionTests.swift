import Foundation
import Testing

@testable import Marfa
@testable import MarfaAPI

extension LiveWorkingCopies {
    @Suite(
        .enabled(if: Live.server != nil, "set MARFA_API_URL and MARFA_API_KEY to run against a server"),
        .timeLimit(.minutes(2)))
    struct LiveTypeDefinition {
        private static let guidance =
            #"Say \"why\", not only \\ what.\nTab\there, a bell \u0007, é, e\u0301, 漢字, a line\u2028separator, 👩‍👩‍👧 and 𝄞. "#
            + String(repeating: "Ünïcode 📚 guidance. ", count: 40)

        // The members of `fields`, `tables`, `columns` and `items_fields` are out of alphabetical order on purpose.
        private static func parent(_ id: String) -> String {
            """
            {"id":"\(id)","label":"Reading","plural":"Readings","description":"Something read.",
             "guidance":"\(guidance)","roles":["container"],"link_field":"link",
             "fields":{
               "title":{"type":"string","required":true,"label":"Title","description":"What it is called."},
               "stage":{"type":"status","status_values":[
                 {"value":"todo","group":"not_started","description":"Not begun."},
                 {"value":"reading","group":"in_progress"},{"value":"done","group":"completed"}]},
               "link":{"type":"string"},
               "score":{"type":"number","minimum":0.1,"maximum":123456789012345680000},
               "people":{"type":"array","items_type":"object","items_fields":{
                 "name":{"type":"string","label":"Name"},"email":{"type":"email"},"alias":{"type":"string"}}},
               "notes":{"type":"string","description":"Free text."}},
             "tables":{
               "steps":{"columns":{
                 "note":{"type":"string"},"day":{"type":"date"},
                 "count":{"type":"integer","adds_up":"sum","label":"Count"},"at":{"type":"datetime"}}},
               "lines":{"columns":{"text":{"type":"string"},"page":{"type":"integer"}}}},
             "version_policy":{"recent_days":7,"max_versions":100},
             "merge_policy":{"fields":{"notes":"keep_both_copies"}},
             "retention_policy":{"feed_days":30},
             "display_hints":{"title_field":"title","body_field":"notes","name_from_body":false,"icon":"lucide:book"}}
            """
        }

        private static func child(_ id: String, of parent: String) -> String {
            """
            {"id":"\(id)","parent":"\(parent)","label":"Essay","description":"A long reading.",
             "fields":{
               "topic":{"type":"string","label":"Topic"},
               "title":{"type":"string","required":true,"label":"Headline"},
               "authors":{"type":"array","items_type":"object","items_fields":{
                 "surname":{"type":"string"},"given":{"type":"string","label":"Given name"}}},
               "area":{"type":"enum","enum_values":["science","arts"]}},
             "tables":{"quotes":{"columns":{"words":{"type":"string"},"page":{"type":"integer"}}}},
             "version_policy":{"max_versions":5},"merge_policy":{"default":"last_writer_wins"},
             "retention_policy":{"feed_days":null}}
            """
        }

        private static func register(_ definition: String, on server: Server) async throws {
            _ = try await server.send("POST", "/types", body: Data(definition.utf8), timeout: .seconds(20))
        }

        // The first replace after a register moves `display_hints` and `retention_policy` in the listing, in whatever
        // order they are sent.
        private static func settle(_ id: String, _ definition: String, on server: Server) async throws {
            let listed = try #require(try await listing(server)[id])
            let revision = try #require(try JSONObject(json: listed)["revision"]?.string)
            let body = #"{"revision":"\#(revision)","# + definition.dropFirst()
            _ = try await server.send("PUT", "/types/\(id)", body: Data(body.utf8), timeout: .seconds(20))
        }

        // Each listed type's own text, cut out of the answer, so no reader can hide a change of order.
        private static func listing(_ server: Server) async throws -> [String: String] {
            let bytes = [UInt8](try await server.send("GET", "/types", timeout: .seconds(20)))
            var entries: [String: String] = [:]
            var (depth, start, quoted, escaped) = (0, 0, false, false)
            for (index, byte) in bytes.enumerated() {
                if quoted {
                    quoted = escaped || byte != UInt8(ascii: "\"")
                    escaped = !escaped && byte == UInt8(ascii: "\\")
                    continue
                }
                switch byte {
                case UInt8(ascii: "\""): quoted = true
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    depth += 1
                    if depth == 3 { start = index }
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    if depth == 3 {
                        let text = String(decoding: bytes[start...index], as: UTF8.self)
                        entries[try #require(try JSONObject(json: text)["id"]?.string)] = text
                    }
                    depth -= 1
                default: break
                }
            }
            return entries
        }

        private static func label(_ field: String, _ label: String, in definition: inout JSONObject) throws {
            var fields = try #require(definition["fields"]?.object)
            var changed = try #require(fields[field]?.object)
            changed["label"] = .string(label)
            fields[field] = .object(changed)
            definition["fields"] = .object(fields)
        }

        @Test(arguments: [false, true])
        func changingOneFieldLabelThroughTheReadChangesOnlyThatLabelAndTheRevision(inSubtype: Bool) async throws {
            let server = try #require(Live.server)
            let suffix = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            let parent = "user.swift\(suffix).reading"
            let child = "user.swift\(suffix).essay"
            let (id, field, old) = inSubtype ? (child, "topic", "Topic") : (parent, "title", "Title")
            try await Self.register(Self.parent(parent), on: server)
            do {
                try await Self.register(Self.child(child, of: parent), on: server)
                try await Self.settle(id, inSubtype ? Self.child(child, of: parent) : Self.parent(parent), on: server)
                let before = try #require(try await Self.listing(server)[id])
                let read = try await server.definition(ofItemType: id)
                #expect(read["roles"] == (inSubtype ? nil : ["container"]))

                let unchanged = try await server.replace(itemType: id, with: read)
                #expect(read["revision"]?.string == unchanged.value2.revision)
                #expect(try await Self.listing(server)[id] == before)

                var edited = read
                try Self.label(field, "Subject", in: &edited)
                let replaced = try await server.replace(itemType: id, with: edited)
                let revision = try #require(read["revision"]?.string)
                #expect(replaced.value2.revision != revision)
                let expected =
                    before
                    .replacing(#""label":"\#(old)""#, with: #""label":"Subject""#, maxReplacements: 1)
                    .replacing(revision, with: replaced.value2.revision)
                #expect(expected != before)
                #expect(try await Self.listing(server)[id] == expected)

                let stale = await #expect(throws: MarfaError.self) {
                    try await server.replace(itemType: id, with: read)
                }
                guard case .versionConflict? = stale else {
                    Issue.record("\(String(describing: stale))")
                    throw try #require(stale)
                }
                #expect(try await Self.listing(server)[id] == expected)
            } catch {
                try? await Self.remove([child, parent], server)
                throw error
            }
            try await Self.remove([child, parent], server)
        }

        @Test func anIntegerAboveInt64RefusesTheReadRatherThanChangeTheType() async throws {
            let server = try #require(Live.server)
            let id = "user.swift\(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")).count"
            try await Self.register(
                #"{"id":"\#(id)","fields":{"count":{"type":"integer","maximum":18446744073709551615}}}"#, on: server)
            let listed = try #require(try await Self.listing(server)[id])
            let error = await #expect(throws: MarfaError.self) { try await server.definition(ofItemType: id) }
            let revision = try JSONObject(json: listed)["revision"]?.string
            try await Client(server).delete(itemType: id, revision: revision)
            #expect(listed.contains(#""maximum":18446744073709551615"#), "the server lists the number whole")
            guard case .decoding(let message)? = error else {
                Issue.record("\(String(describing: error))")
                return
            }
            #expect(message.hasSuffix("at fields.count.maximum"))
        }

        @Test func everyTypeAFreshServerShipsReadsAsItIsListedWithoutWhatIsWorkedOut() async throws {
            let server = try #require(Live.server)
            let listed = try await Self.listing(server)
            #expect(listed["core.note"] != nil)
            for (id, text) in listed {
                var expected = try JSONObject(json: text)
                let own = try #require(expected["own_roles"]?.array)
                expected["roles"] = own.isEmpty ? nil : .array(own)
                for member in ["own_roles", "conflicts", "creatable", "provenance", "ancestor_guidance"] {
                    expected[member] = nil
                }
                #expect(try await server.definition(ofItemType: id).json() == expected.json())
            }
        }

        private static func remove(_ ids: [String], _ server: Server) async throws {
            for id in ids {
                let revision = try await listing(server)[id].flatMap { try JSONObject(json: $0)["revision"]?.string }
                try await Client(server).delete(itemType: id, revision: revision)
            }
        }
    }
}
