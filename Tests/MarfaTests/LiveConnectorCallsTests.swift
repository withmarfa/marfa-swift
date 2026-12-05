import Foundation
import MarfaAPI
import Testing

@testable import Marfa

@Suite(
    .serialized,
    .enabled(if: OwnServer.monorepo != nil, "set MARFA_MONOREPO to a marfa checkout whose server is built"),
    .timeLimit(.minutes(5)))
struct LiveConnectorCalls {
    private static func bundle(name: String, type: String) -> Data {
        Data(
            """
            {  "name": "\(name)",   "format": 1,
               "title": "Live connector",  "description": "A plugin the live test installs.", "mark": "lucide:box",
               "maker": "Tests", "marfa": "0.0.1", "version": "1.0.0", "edge_types": [ ],
               "types": [ { "id": "\(type)", "description": "A thing.", "fields": { "title": { "type": "string" } } } ],
               "connector": { "source": "\(name)", "source_name": "Live", "runs": { "on": "host" },
                              "kinds": [ { "name": "thing", "type": "\(type)", "direction": "in" } ] }
            }

            """.utf8)
    }

    @Test func aConnectorIsControlledMappedAndPreviewedAgainstARealServer() async throws {
        let own = try await OwnServer.boot()
        do {
            try await Self.run(own.server)
        } catch {
            try await own.end()
            throw error
        }
        try await own.end()
    }

    private static func run(_ server: Server) async throws {
        let part = UUID().uuidString.prefix(8).lowercased()
        let name = "live-\(part)"
        try await server.install(pluginBundle: bundle(name: name, type: "common.live\(part)"))

        let plugin = try await server.plugin(named: name)
        #expect(plugin.connector?.source == name && plugin.connectorHost == nil)
        #expect(try await server.plugins().contains { $0.name == name })

        let host = try await server.createConnectorHost(named: "Studio \(part)")
        #expect(host.host.isLinked == false && !host.code.isEmpty && host.host.connectors.isEmpty)
        let assigned = try await server.assignConnector(ofPlugin: name, toHost: host.host.id)
        #expect(assigned.host == host.host.id)
        #expect(try await server.connectorHost(id: host.host.id).connectors.map(\.plugin) == [name])
        #expect(try await server.connectorHosts().contains { $0.id == host.host.id })

        let relinked = try await server.createConnectorHostLink(id: host.host.id)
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
