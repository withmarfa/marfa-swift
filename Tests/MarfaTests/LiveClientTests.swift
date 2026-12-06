import Foundation
import MarfaAPI
import Testing

@testable import Marfa

extension LiveWorkingCopies {
    @Suite(
        .enabled(if: Live.server != nil, "set MARFA_API_URL and MARFA_API_KEY to run against a server"),
        .timeLimit(.minutes(1)))
    struct LiveClient {
        @Test func anAppRegistersChecksReplacesAndDeletesItsTypes() async throws {
            let api = Client(try #require(Live.server))
            let suffix = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            let id = "app.swift\(suffix).entry"
            let title = Components.Schemas.FieldDefinition(_type: .string, required: true)
            let definition = Components.Schemas.TypeDefinitionInput(
                fields: .init(additionalProperties: ["title": title]), id: id)

            let checked = try await api.check(itemType: definition)
            #expect(checked._type.id == id)
            await #expect(throws: MarfaError.self) { try await api.replace(itemType: id, with: .init(fields: .init())) }

            let registered = try await api.register(itemType: definition)
            #expect(registered.value1.id == id)
            #expect(registered.value1.fields.additionalProperties.keys.sorted() == ["title"])

            let notes = Components.Schemas.FieldDefinition(_type: .string)
            let replaced = try await api.replace(
                itemType: id,
                with: .init(
                    fields: .init(additionalProperties: ["title": title, "notes": notes]),
                    revision: registered.value2.revision))
            #expect(replaced.value1.fields.additionalProperties.keys.sorted() == ["notes", "title"])

            try await api.delete(itemType: id, revision: replaced.value2.revision)
            let gone = await #expect(throws: MarfaError.self) { try await api.delete(itemType: id, revision: nil) }
            #expect(gone?.code() == "not_found", "\(String(describing: gone))")

            let edge = "app.swift\(suffix).follows"
            let server = try #require(Live.server)
            let made = try await server.register(edgeType: NewEdgeType(id: edge, cardinality: .manyToMany))
            #expect(made.edgeType.id == edge && made.isNew)
            #expect(try await server.edgeTypes().contains { $0.id == edge })
            try await server.delete(edgeType: edge)
            #expect(try await !server.edgeTypes().contains { $0.id == edge })
        }

        private static func suffix() -> String {
            UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        }

        private static func revision(of id: String, _ api: Client) async throws -> String {
            try await api.getType(path: .init(id: id)).ok.body.json.value2.revision
        }

        @Test func anEdgeTypeNamesBothEndsAndAnUnregisteredReverseLabelIsTheLabel() async throws {
            let one = "app.swift\(Self.suffix()).parent"
            let two = "app.swift\(Self.suffix()).related"

            let server = try #require(Live.server)
            let named = try await server.register(
                edgeType: NewEdgeType(id: one, label: "Children", reverseLabel: "Parent", cardinality: .oneToMany)
            ).edgeType
            #expect(named.label == "Children" && named.reverseLabel == "Parent")
            let alike = try await server.register(
                edgeType: NewEdgeType(id: two, label: "Related to", cardinality: .manyToMany)
            ).edgeType
            #expect(alike.reverseLabel == "Related to", "no reverse label, so the label names both ends")

            let listed = try await server.edgeTypes()
            #expect(listed.first { $0.id == one }?.reverseLabel == "Parent")
            #expect(listed.first { $0.id == two }?.reverseLabel == "Related to")

            let copy = try await WorkingCopy.open(store: Live.store(), server: Live.server)
            _ = try await copy.hydrate(types: ["core.note"], tier: .all, edgeTypes: [one, two])
            let held = try await copy.catalog.edgeType(one)
            #expect(held.label == "Children" && held.reverseLabel == "Parent")
            #expect(try await copy.catalog.edgeType(two).reverseLabel == "Related to")
            for id in [one, two] { try await server.delete(edgeType: id) }
            await copy.close()
        }

        @Test func anOwnerIconIsSetClearedAndReadBackFromTheType() async throws {
            let api = Client(try #require(Live.server))
            let id = "app.swift\(Self.suffix()).icon"
            let title = Components.Schemas.FieldDefinition(_type: .string)
            _ = try await api.register(
                itemType: .init(
                    fields: .init(additionalProperties: ["title": title]), displayHints: .init(icon: "lucide:folder"),
                    id: id))
            func stored() async throws -> String? {
                try await api.getType(path: .init(id: id)).ok.body.json.value1.displayHints?.icon
            }
            #expect(try await stored() == "lucide:folder", "the author's icon shows before the owner chooses")

            let server = try #require(Live.server)
            let set = try await server.setTypeIcon("lucide:book-open", ofType: id)
            #expect(set == "lucide:book-open")
            #expect(try await stored() == "lucide:book-open", "a read of the type shows the owner's icon")

            let brand = try await server.setTypeIcon("simple-icons:github", ofType: id)
            #expect(brand == "simple-icons:github", "a brand mark is an accepted icon")
            try await server.setTypeIcon("lucide:book-open", ofType: id)

            for refusedID in ["lucide:no-such-icon", "book-open", "no-such-set:github"] {
                let refused = await #expect(throws: MarfaError.self) {
                    try await server.setTypeIcon(refusedID, ofType: id)
                }
                guard case .validation(let code, _, _, _)? = refused else {
                    Issue.record("expected a validation refusal for \(refusedID), got \(String(describing: refused))")
                    return
                }
                #expect(code == "invalid_schema", "\(refusedID)")
                #expect(try await stored() == "lucide:book-open", "a refused ID changes nothing")
            }

            let cleared = try await server.setTypeIcon(nil, ofType: id)
            #expect(cleared == "lucide:folder")
            #expect(try await stored() == "lucide:folder", "clearing brings the author's icon back")
            #expect(
                try await server.setTypeIcon(nil, ofType: id) == "lucide:folder",
                "clearing twice is fine")

            try await api.delete(itemType: id, revision: Self.revision(of: id, api))
        }

        @Test func healthIsReadWithNoCredentialAndWithTheKey() async throws {
            let server = try #require(Live.server)
            let open = try await Server(url: server.url, key: "").health()
            #expect(open.status == .ok || open.status == .degraded)
            #expect(open.components.database.status == .ok && open.components.blobStorage.status == .ok)
            #expect(open.housekeeping == nil, "a read with no credential gets no housekeeping")
            #expect(open.backups.lastBackup == nil && open.backups.failures == nil)

            let granted = try await server.health()
            #expect(granted.components.database.status == .ok)
            let key = try await Client(server).getCurrentKey().ok.body.json
            if key.permissions.map(\.rawValue).contains("instance.read") {
                #expect(granted.housekeeping != nil, "a key holding instance.read gets housekeeping")
                #expect(granted.backups.failures != nil)
            } else {
                #expect(granted.housekeeping == nil)
            }
        }

        private static func movable(_ api: Client, count: Int) async throws -> (from: String, to: String) {
            let name = Self.suffix()
            let title = Components.Schemas.FieldDefinition(_type: .string)
            let fields = Components.Schemas.TypeDefinitionInput.FieldsPayload(additionalProperties: ["title": title])
            let from = "swift\(name).old"
            let to = "swift\(name).new"
            _ = try await api.register(itemType: .init(fields: fields, id: from))
            _ = try await api.register(itemType: .init(fields: fields, id: to))
            let server = try #require(Live.server)
            var request = URLRequest(url: server.url.appending(path: "items/bulk"))
            request.httpMethod = "POST"
            request.setValue("Bearer \(server.key)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let items: [JSONValue] = (0..<count).map {
                ["type": .string(from), "properties": ["title": .string("t\($0)")]]
            }
            let payload: JSONObject = ["items": .array(items)]
            request.httpBody = Data(try payload.json().utf8)
            let (body, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode
            try #require(
                status == 200,
                "creating \(count) items answered \(status ?? 0): \(String(decoding: body, as: UTF8.self))")
            return (from, to)
        }

        @Test func aMoveIsPreviewedThenRunAndFollowedToItsResult() async throws {
            let api = Client(try #require(Live.server))
            let (from, to) = try await Self.movable(api, count: 3)

            let preview = try await api.previewMove(ofType: from, to: to)
            #expect(preview.dryRun && preview.matched == 3 && preview.ids.count == 3)
            let again = try await api.previewMove(ofType: from, to: to)
            #expect(again.matched == 3, "the preview moved nothing")

            let started = try await api.startMove(ofType: from, to: to)
            #expect(started.action == "type_move")
            let job = try await api.follow(moveJob: started.id)
            #expect(job.status == .completed)
            let result = try #require(job.result)
            #expect(result.succeeded == 3 && result.remaining == 0 && result.remainingHidden == false)
            #expect(result.settingsRewritten == true)
            #expect(try await api.previewMove(ofType: from, to: to).matched == 0, "nothing is left to move")

            try await api.delete(itemType: from, revision: Self.revision(of: from, api))
            try await api.delete(itemType: to, force: true, revision: Self.revision(of: to, api))
        }

        @Test func aMoveCancelledPartwayLeavesItsSettingsAndARerunFinishesIt() async throws {
            let api = Client(try #require(Live.server))
            let (from, to) = try await Self.movable(api, count: 600)
            let view = try await Live.writeView([
                "title": .string("Moving \(Self.suffix())"), "query": ["types": [.string(from)]],
            ])

            let started = try await api.startMove(ofType: from, to: to)
            let stopped = try await api.cancel(moveJob: started.id)
            let ended = try await api.follow(moveJob: stopped.id)
            // The server may finish the job before the cancel reaches it; that answer is a completed job.
            #expect(ended.status == .canceled || ended.status == .completed, "\(ended)")
            let afterwards = try await api.previewMove(ofType: from, to: to)
            #expect(afterwards.matched == 600 - ended.succeeded, "what it moved stays moved")
            if ended.status == .canceled {
                #expect(ended.succeeded < 600, "it stopped before the end")
                #expect(afterwards.settings.contains { $0.id == view }, "no setting was rewritten")
            }

            let finished = try await api.follow(moveJob: try await api.startMove(ofType: from, to: to).id)
            #expect(finished.status == .completed && finished.result?.remaining == 0)
            #expect(finished.result?.settingsRewritten == true)

            let done = try await api.cancel(moveJob: finished.id)
            #expect(done.status == .completed, "the witness: a job that ended is answered as it ended")
            try await Live.deleteView(view)
            try await api.delete(itemType: from, revision: Self.revision(of: from, api))
            try await api.delete(itemType: to, force: true, revision: Self.revision(of: to, api))
        }

        @Test func aDeleteRefusedWhileAViewNamesTheTypeSaysTheTypeIsInUse() async throws {
            let api = Client(try #require(Live.server))
            let (from, to) = try await Self.movable(api, count: 0)
            let view = try await Live.writeView([
                "title": .string("Names \(Self.suffix())"), "query": ["types": [.string(from)]],
            ])

            let held = try await Self.revision(of: from, api)
            let refused = await #expect(throws: MarfaError.self) {
                try await api.delete(itemType: from, revision: held)
            }
            guard case .server(let status, let code, let message, _, _)? = refused else {
                Issue.record("refused as \(String(describing: refused))")
                return
            }
            #expect(status == 409 && code == "type_in_use")
            #expect(message.contains(from), "\(message)")
            let named = refused?.server?.details?.object?["settings"]?.array ?? []
            #expect(
                named.contains { $0.object?["kind"]?.string == "view" && $0.object?["id"]?.string == view },
                "\(String(describing: refused?.server?.details))")

            // The witness: a type no setting names is deleted.
            try await api.delete(itemType: to, revision: Self.revision(of: to, api))

            try await Live.deleteView(view)
            try await api.delete(itemType: from, revision: Self.revision(of: from, api))
        }

        @Test func clearingAConnectorsHostLeavesItOnNoHost() async throws {
            let api = Client(try #require(Live.server))
            let part = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
            let name = "host-\(part)"
            let root = "host\(part)"
            let bundle = Data(
                """
                {"format":1,"name":"\(name)","title":"Host clear","description":"A connector the live test assigns and clears.","mark":"lucide:rss","maker":"Tests","marfa":"0.0.1","version":"1.0.0","types":[{"id":"\(root).entry","description":"An entry.","fields":{"note":{"type":"string"}}}],"edge_types":[],"connector":{"source":"\(name)","source_name":"Example service","source_mark":"lucide:rss","kinds":[{"name":"entry","type":"\(root).entry","direction":"in"}],"runs":{"on":"host"}}}
                """.utf8)
            let decoded = try JSONDecoder().decode(Components.Schemas.PluginBundle.self, from: bundle)
            let installed = try await api.installPlugin(body: .json(decoded)).created.body.json
            #expect(installed.connectorHost == nil, "a new connector starts on no host")

            let made = try await api.createConnectorHost(body: .json(.init(name: "Host \(part)"))).created.body.json
            let hostID = made.host.value1.id
            let assigned = try await api.replacePluginConnectorHost(
                path: .init(name: name), body: .json(.init(host: .value(hostID)))
            ).ok.body.json
            #expect(assigned.host == hostID)
            #expect(try await api.getPlugin(path: .init(name: name)).ok.body.json.connectorHost == hostID)

            let cleared = try await api.replacePluginConnectorHost(
                path: .init(name: name), body: .json(.init(host: .null))
            ).ok.body.json
            #expect(cleared.host == nil)
            #expect(
                try await api.getPlugin(path: .init(name: name)).ok.body.json.connectorHost == nil,
                "clearing the host leaves the connector on no host")
        }
    }
}
