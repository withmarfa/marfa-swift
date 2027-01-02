import Foundation
import Testing

@testable import Marfa
@testable import MarfaAPI

@Suite(
    .serialized,
    .enabled(if: OwnServer.monorepo != nil, "set MARFA_MONOREPO to a marfa checkout whose server is built"),
    .timeLimit(.minutes(5)))
struct LiveConnectorCalls {
    private static func bundle(name: String, type: String, source: String? = nil) -> Data {
        Data(
            """
            {  "name": "\(name)",   "format": 1,
               "title": "Live connector",  "description": "A plugin the live test installs.", "mark": "lucide:box",
               "maker": "Tests", "marfa": "0.0.1", "version": "1.0.0", "edge_types": [ ],
               "types": [ { "id": "\(type)", "description": "A thing.", "fields": { "title": { "type": "string" } } } ],
               "connector": { "source": "\(source ?? name)", "source_name": "Live", "runs": { "on": "host" },
                              "kinds": [ { "name": "thing", "type": "\(type)", "direction": "in" } ] }
            }

            """.utf8)
    }

    @Test func aConnectorIsControlledMappedAndPreviewedAgainstARealServer() async throws {
        try await Self.withOwn { own, owner in try await Self.run(own.server, owner: owner) }
    }

    @Test func whatARemovedPluginsConnectorLeftIsListedAndDeleted() async throws {
        try await Self.withOwn { own, owner in try await Self.leftBehind(own, owner: owner) }
    }

    // The calls a connector and its host make, which this package does not: the answer's members.
    private static func sent(
        _ own: OwnServer, _ method: String, _ path: String, key: String?, _ body: [String: Any]? = nil
    ) async throws -> [String: Any] {
        var request = URLRequest(url: try #require(URL(string: "\(own.url.absoluteString)/\(path)")))
        request.httpMethod = method
        if let key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = try #require((response as? HTTPURLResponse)?.statusCode)
        let text = String(decoding: data, as: UTF8.self)
        try #require((200..<300).contains(status), "\(method) \(path) answered \(status): \(text)")
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func leftBehind(_ own: OwnServer, owner: Server) async throws {
        let server = own.server
        let part = UUID().uuidString.prefix(8).lowercased()
        let name = "kept-\(part)"
        let type = "common.kept\(part)"
        // A code that a path must escape.
        let source = "\(name)/a?b#c% d"
        let plugin = bundle(name: name, type: type, source: source)
        try await server.install(pluginBundle: plugin)

        let host = try await owner.createConnectorHost(named: "Kept \(part)")
        try await server.assignConnector(ofPlugin: name, toHost: host.host.id)
        let redeemed = try await sent(own, "POST", "connector-hosts/redeem", key: nil, ["code": host.code])
        let minted = try await sent(
            own, "POST", "connector-hosts/self/connectors/\(name)/key", key: try #require(redeemed["key"] as? String))
        let key = try #require(minted["key"] as? String)
        let registration = try await sent(own, "POST", "connectors", key: key, ["name": "Kept"])
        let connector = try #require(registration["id"] as? String)
        _ = try await sent(own, "POST", "connectors/\(connector)/hold", key: key, ["process": part])
        _ = try await sent(
            own, "PUT", "connectors/\(connector)/state", key: key, ["process": part, "state": ["cursor": "1"]])
        var items: [(id: String, version: Int)] = []
        for title in ["stays", "purged"] {
            let made = try await sent(own, "POST", "items", key: key, ["type": type, "properties": ["title": title]])
            let item = try #require(made["item"] as? [String: Any])
            items.append((try #require(item["id"] as? String), try #require(item["version"] as? Int)))
        }
        _ = try await sent(
            own, "POST", "connectors/\(connector)/agreements", key: key,
            ["process": part, "set": items.map { ["item_id": $0.id, "waiting": false, "record": [:], "link": $0.id] }])
        // Purging the second turns its agreement into a purged link.
        let purged = items[1]
        _ = try await sent(own, "DELETE", "items/\(purged.id)?version=\(purged.version)", key: own.key)
        let trashed = try await sent(own, "GET", "items/\(purged.id)?state=trashed", key: own.key)
        let version = try #require((trashed["item"] as? [String: Any])?["version"] as? Int)
        _ = try await sent(own, "POST", "items/\(purged.id)/purge?version=\(version)", key: own.key)

        func listed() async throws -> [KeptConnectorSource] {
            try await server.keptConnectorSources().filter { $0.source == source }
        }
        #expect(try await listed().isEmpty)
        do {
            _ = try await server.deleteKeptConnectorSource(source)
            Issue.record("the source of a registered connector was deleted")
        } catch {
            #expect(error.connectorRefusal == .sourceRegistered(connectorID: connector))
        }

        let removal = try await server.removePlugin(named: name)
        #expect(removal.keptConnector == .init(source: source, hasState: true, agreements: 1, purgedLinks: 1))
        let left = KeptConnectorSource(source: source, plugin: nil, hasState: true, agreements: 1, purgedLinks: 1)
        #expect(try await listed() == [left])

        try await server.install(pluginBundle: plugin)
        let held = KeptConnectorSource(source: source, plugin: name, hasState: true, agreements: 1, purgedLinks: 1)
        #expect(try await listed() == [held])
        do {
            _ = try await server.deleteKeptConnectorSource(source, expecting: "01a1011b-b5e5-7be6-8f3b-77492475b5a4")
            Issue.record("a delete meant for another instance was taken")
        } catch {
            guard case .instanceChanged = error else {
                Issue.record("\(error)")
                return
            }
        }
        #expect(try await listed() == [held])

        #expect(try await server.deleteKeptConnectorSource(source) == held)
        #expect(try await listed().isEmpty)
        do {
            _ = try await server.deleteKeptConnectorSource(source)
            Issue.record("a source with nothing kept was deleted")
        } catch {
            #expect(error.connectorRefusal == .sourceNotFound)
        }
    }

    @Test func clearingAConnectorsHostLeavesItOnNoHost() async throws {
        try await Self.withOwn { own, owner in try await Self.clearHost(Client(own.server), Client(owner)) }
    }

    private static func clearHost(_ api: Client, _ owner: Client) async throws {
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

        let made = try await owner.createConnectorHost(body: .json(.init(name: "Host \(part)"))).created.body.json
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

    private static func withOwn(_ body: (_ own: OwnServer, _ owner: Server) async throws -> Void) async throws {
        let own = try await OwnServer.boot()
        do {
            try await own.withRecentSignIn { owner in try await body(own, owner) }
        } catch {
            try await own.end()
            throw error
        }
        try await own.end()
    }

    private static func run(_ server: Server, owner: Server) async throws {
        let part = UUID().uuidString.prefix(8).lowercased()
        let name = "live-\(part)"
        try await server.install(pluginBundle: bundle(name: name, type: "common.live\(part)"))

        let plugin = try await server.plugin(named: name)
        #expect(plugin.connector?.source == name && plugin.connectorHost == nil)
        #expect(try await server.plugins().contains { $0.name == name })

        do {
            _ = try await server.createConnectorHost(named: "Studio \(part)")
            Issue.record("a key made a connector host")
        } catch {
            guard case .appSignInRequired = error else {
                Issue.record("\(error)")
                return
            }
        }
        let host = try await owner.createConnectorHost(named: "Studio \(part)")
        #expect(host.host.isLinked == false && !host.code.isEmpty && host.host.connectors.isEmpty)
        let assigned = try await server.assignConnector(ofPlugin: name, toHost: host.host.id)
        #expect(assigned.host == host.host.id)
        #expect(try await server.connectorHost(id: host.host.id).connectors.map(\.plugin) == [name])
        #expect(try await server.connectorHosts().contains { $0.id == host.host.id })

        let relinked = try await owner.createConnectorHostLink(id: host.host.id)
        #expect(relinked.code != host.code && !relinked.code.isEmpty && relinked.host.id == host.host.id)
        #expect(relinked.host.linkExpiresAt != nil && relinked.expiresAt > Date())

        var control = try await server.connectorControl(ofPlugin: name)
        #expect(control.host == host.host.id && !control.isPaused)
        control = try await server.pauseConnector(ofPlugin: name)
        #expect(control.isPaused)
        do {
            _ = try await server.runConnectorNow(ofPlugin: name)
            Issue.record("a paused connector took a run")
        } catch {
            #expect(error.connectorRefusal == .paused)
        }
        control = try await server.resumeConnector(ofPlugin: name)
        #expect(!control.isPaused)
        control = try await server.runConnectorNow(ofPlugin: name)
        #expect(control.runRequestedAt != nil)
        control = try await server.setConnectorInterval(30, ofPlugin: name)
        #expect(control.runEveryMinutesSet == 30 && control.runEveryMinutes == 30)
        control = try await server.clearConnectorInterval(ofPlugin: name)
        #expect(control.runEveryMinutesSet == nil)

        let mapping = try await server.connectorMapping(ofPlugin: name)
        #expect(mapping.kinds.keys.contains("thing"))
        try await server.saveConnectorMapping(mapping, ofPlugin: name)
        do {
            try await server.saveConnectorMapping(mapping, ofPlugin: name)
            Issue.record("a save at an old version was taken")
        } catch {
            guard case .mappingStale(let current?)? = error.connectorRefusal, current > mapping.version else {
                Issue.record("\(error)")
                return
            }
        }
        let current = try await server.connectorMapping(ofPlugin: name)
        #expect(current.version > mapping.version)
        let count = try await server.rewriteConnectorItems(ofPlugin: name, dryRun: true)
        #expect(count.isDryRun && count.number == nil)

        let preview = try await server.createMappingPreview(ofPlugin: name, kind: "thing")
        #expect(preview.status == .pending && preview.result == nil)
        #expect(try await server.mappingPreview(id: preview.id, ofPlugin: name).id == preview.id)
        #expect(try await server.mappingPreviews(ofPlugin: name).map(\.id).contains(preview.id))

        #expect(try await server.connectors().filter { $0.source == name }.isEmpty)
        let nothing = "00000000-0000-7000-8000-000000000000"
        do {
            _ = try await server.connector(id: nothing)
            Issue.record("a connector nothing holds was read")
        } catch {
            #expect(error.connectorRefusal == .connectorNotFound)
        }
        do {
            _ = try await server.connectorRuns(id: nothing)
            Issue.record("the runs of a connector nothing holds were read")
        } catch {
            #expect(error.connectorRefusal == .connectorNotFound)
        }

        let removedHost = try await server.deleteConnectorHost(id: host.host.id)
        #expect(removedHost.id == host.host.id && removedHost.unassigned == [name])
        do {
            _ = try await server.connectorHost(id: host.host.id)
            Issue.record("a deleted host was read")
        } catch {
            #expect(error.connectorRefusal == .connectorHostNotFound)
        }

        let removal = try await server.removePlugin(named: name)
        #expect(removal.name == name && removal.removedConnector?.source == name)
        #expect(removal.keptTypes == ["common.live\(part)"])
        do {
            _ = try await server.plugin(named: name)
            Issue.record("a removed plugin was read")
        } catch {
            #expect(error.connectorRefusal == .pluginNotFound)
        }
    }
}
