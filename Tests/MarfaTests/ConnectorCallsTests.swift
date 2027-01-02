import Foundation
import Testing

@testable import Marfa
@testable import MarfaAPI

private let contract = ["X-Marfa-Contract": String(marfaContractVersion)]
private let instance = "01a1011b-b5e5-7be6-8f3b-77492475b5a4"
private let service = "com.withmarfa.marfa-swift.tests"

private func ok(_ text: String, status: Int = 200) -> ScriptedAuthServer.Reply {
    .raw(status, Data(text.utf8), headers: contract)
}

private func refused(_ status: Int, _ code: String, details: [String: any Sendable]? = nil)
    -> ScriptedAuthServer.Reply
{
    var error: [String: any Sendable] = ["code": code, "message": "scripted \(code)"]
    if let details { error["details"] = details }
    return .json(status, ["error": error], headers: contract)
}

private let controlJSON = """
    {"plugin":"rss","source":"rss","host":null,"registration":null,"paused":false,"run_requested_at":null,
     "mapping_version":0,"rewrites":0,"previews":0,"run_every_minutes":15,"run_every_minutes_default":15,
     "run_every_minutes_set":null,"host_sandbox":null}
    """

private let hostJSON = """
    {"id":"h1","name":"Studio","created_at":"2026-11-21T10:00:00.000Z","updated_at":"2026-11-21T10:00:00Z",
     "last_seen_at":null,"linked":false,"link_expires_at":"2026-11-21T10:15:00.000Z",
     "connectors":[{"plugin":"rss","version":"1.0.0","key_minted":false}]}
    """

private let previewJSON = """
    {"id":"p1","kind":"feed","item_id":null,"mapping":null,"status":"pending","result":null,"error":null,
     "created_at":"2026-11-21T10:00:00.000Z","expires_at":"2026-11-21T10:10:00.000Z","answered_at":null}
    """

private func withServer(_ scripted: ScriptedAuthServer, _ body: @Sendable (Server) async throws -> Void) async throws {
    try await inIsolatedKeychainAsync { keychain, _ async throws in
        let authorization = try Authorization(
            server: scripted.url, client: .init(name: "Connector tests", scopes: ["connectors:manage"]),
            keychain: keychain, service: service, transport: scripted.transport())
        try authorization.place.keep(
            KeptSignIn(
                clientId: "client-1", grantTypes: ["refresh_token"], redirect: nil, accessToken: "at-1",
                refreshToken: "rt-1", scope: "connectors:manage offline_access",
                tokenEndpoint: "\(scripted.origin)/oauth/token",
                revocationEndpoint: "\(scripted.origin)/oauth/revoke"))
        try await body(try Server(url: scripted.url, credential: #require(try authorization.credential())))
    }
}

private func failure(_ call: () async throws -> some Any) async -> MarfaError? {
    do {
        _ = try await call()
        return nil
    } catch {
        return error as? MarfaError
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ConnectorCallsTests {
    @Test func eachCallSendsItsMethodPathHeaderAndBody() async throws {
        let scripted = ScriptedAuthServer { _ in ok(controlJSON) }
        try await withServer(scripted) { server in
            _ = try await server.connectorControl(ofPlugin: "rss")
            _ = try await server.pauseConnector(ofPlugin: "rss", expecting: instance)
            _ = try await server.resumeConnector(ofPlugin: "rss")
            _ = try await server.runConnectorNow(ofPlugin: "rss")
            _ = try await server.setConnectorInterval(30, ofPlugin: "rss", expecting: instance)
            _ = try await server.clearConnectorInterval(ofPlugin: "rss")
            let sent = scripted.requests.map { "\($0.method) \($0.path) \($0.headers["X-Marfa-Instance-Id"] ?? "-")" }
            #expect(
                sent == [
                    "GET /plugins/rss/connector -", "POST /plugins/rss/connector/pause \(instance)",
                    "POST /plugins/rss/connector/resume -", "POST /plugins/rss/connector/run -",
                    "PUT /plugins/rss/connector/interval \(instance)", "DELETE /plugins/rss/connector/interval -",
                ])
            #expect(scripted.requests[4].json as NSDictionary == ["every_minutes": 30])
            #expect(scripted.requests[0].headers["Authorization"] == "Bearer at-1")
            #expect(scripted.requests[1].body.isEmpty)
        }
    }

    @Test func hostsAreCreatedLinkedAssignedAndDeleted() async throws {
        let scripted = ScriptedAuthServer { request in
            switch (request.method, request.path) {
            case ("POST", "/connector-hosts"), ("POST", "/connector-hosts/h1/link"):
                ok(
                    "{\"host\":\(hostJSON),\"link\":\"https://x/connect#abc\",\"code\":\"abc\","
                        + "\"expires_at\":\"2026-11-21T10:15:00.000Z\"}", status: 201)
            case ("GET", "/connector-hosts/h1"): ok(hostJSON)
            case ("PUT", _): ok("{\"plugin\":\"rss\",\"source\":\"rss\",\"host\":null,\"key_minted\":false}")
            case ("DELETE", _):
                ok("{\"removed\":{\"id\":\"h1\",\"name\":\"Studio\"},\"revoked_keys\":2,\"unassigned\":[\"rss\"]}")
            default: ok("{\"data\":[\(hostJSON)],\"next_cursor\":null}")
            }
        }
        try await withServer(scripted) { server in
            let made = try await server.createConnectorHost(named: " Studio ", expecting: instance)
            #expect(made.code == "abc" && made.host.name == "Studio" && made.host.isLinked == false)
            #expect(made.expiresAt == Date(timeIntervalSince1970: 1_795_256_100))
            #expect(made.host.updatedAt == made.host.createdAt && made.host.lastSeenAt == nil)
            #expect(made.host.connectors == [.init(plugin: "rss", version: "1.0.0", keyMinted: false)])
            _ = try await server.createConnectorHostLink(id: "h1")
            #expect(try await server.connectorHosts().map(\.id) == ["h1"])
            #expect(try await server.connectorHost(id: "h1").name == "Studio")
            let assigned = try await server.assignConnector(ofPlugin: "rss", toHost: nil)
            #expect(assigned.host == nil && !assigned.keyMinted)
            let removed = try await server.deleteConnectorHost(id: "h1")
            #expect(removed.revokedKeys == 2 && removed.unassigned == ["rss"])
            let bodies = scripted.requests.map { String(decoding: $0.body, as: UTF8.self) }
            #expect(bodies[0] == "{\"name\":\" Studio \"}")
            #expect(bodies[4] == "{\"host\":null}")
            _ = try await server.assignConnector(ofPlugin: "rss", toHost: "h1")
            #expect(String(decoding: scripted.requests.last?.body ?? Data(), as: UTF8.self) == "{\"host\":\"h1\"}")
        }
    }

    @Test func aHostLinkShowsNeitherItsCodeNorItsLinkWhenPrinted() async throws {
        let scripted = ScriptedAuthServer { _ in
            ok(
                "{\"host\":\(hostJSON),\"link\":\"https://x/connect#s3cretc0de\",\"code\":\"s3cretc0de\","
                    + "\"expires_at\":\"2026-11-21T10:15:00.000Z\"}", status: 201)
        }
        try await withServer(scripted) { server in
            let made = try await server.createConnectorHost(named: "Studio")
            #expect(made.code == "s3cretc0de" && made.link.hasSuffix("#s3cretc0de"))
            var dumped = ""
            dump(made, to: &dumped)
            let shown = [
                String(describing: made), String(reflecting: made), "\(made)", dumped,
                String(describing: Mirror(reflecting: made).children.map { "\($0.label ?? ""):\($0.value)" }),
            ]
            for text in shown {
                #expect(!text.contains("s3cretc0de") && !text.contains("connect#") && !text.contains("code"))
            }
            #expect(String(describing: made).contains(made.host.id))
        }
    }

    @Test func removingAPluginSaysWhatWentAndWhatStayed() async throws {
        let scripted = ScriptedAuthServer { _ in
            ok(
                """
                {"removed":{"name":"rss","version":"1.0.0","connector":{"source":"rss","key_id":null,"registrations":["r1"]}},
                 "kept":{"types":["x.a"],"edge_types":[],
                   "connector":{"source":"rss","state":true,"agreements":2,"purged_links":1}},"extra":1}
                """)
        }
        try await withServer(scripted) { server in
            let removal = try await server.removePlugin(named: "rss", expecting: instance)
            #expect(scripted.requests.first?.method == "DELETE" && scripted.requests.first?.path == "/plugins/rss")
            #expect(removal.removedConnector == .init(source: "rss", keyID: nil, registrations: ["r1"]))
            #expect(removal.keptConnector == .init(source: "rss", hasState: true, agreements: 2, purgedLinks: 1))
            #expect(removal.keptTypes == ["x.a"] && removal.version == PluginVersion(major: 1, minor: 0, patch: 0))
            // Marfa before 0.0.179 keeps no purged links and names none.
            scripted.answer { _ in
                ok(
                    """
                    {"removed":{"name":"rss","version":"1.0.0","connector":null},
                     "kept":{"types":[],"edge_types":[],"connector":{"source":"rss","state":true,"agreements":2}}}
                    """)
            }
            let older = try await server.removePlugin(named: "rss")
            #expect(older.keptConnector == .init(source: "rss", hasState: true, agreements: 2, purgedLinks: 0))
        }
    }

    @Test func keptSourcesAreListedAndDeletedUnderAnEscapedCode() async throws {
        let removed = #"{"source":"a/b?c#d%","plugin":null,"state":true,"agreements":2,"purged_links":3}"#
        let held = #"{"source":"rss","plugin":"rss","state":false,"agreements":0,"purged_links":1}"#
        let scripted = ScriptedAuthServer { request in
            request.method == "GET" ? ok("{\"data\":[\(removed),\(held)],\"next_cursor\":null}") : ok(removed)
        }
        try await withServer(scripted) { server in
            let first = KeptConnectorSource(
                source: "a/b?c#d%", plugin: nil, hasState: true, agreements: 2, purgedLinks: 3)
            let second = KeptConnectorSource(
                source: "rss", plugin: "rss", hasState: false, agreements: 0, purgedLinks: 1)
            let listed = try await server.keptConnectorSources()
            let deleted = try await server.deleteKeptConnectorSource(first.source, expecting: instance)
            #expect(listed == [first, second] && deleted == first)
            let sent = scripted.requests.map { "\($0.method) \($0.path) \($0.headers["X-Marfa-Instance-Id"] ?? "-")" }
            #expect(sent == ["GET /connectors/kept -", "DELETE /connectors/kept/a%2Fb%3Fc%23d%25 \(instance)"])
        }
    }

    @Test func aRefusedDeleteOfAKeptSourceSaysWhy() async throws {
        let scripted = ScriptedAuthServer()
        try await withServer(scripted) { server in
            @Sendable func answered(_ reply: ScriptedAuthServer.Reply) async -> MarfaError? {
                scripted.answer { _ in reply }
                return await failure { try await server.deleteKeptConnectorSource("rss") }
            }
            #expect(await answered(refused(404, "source_not_found"))?.connectorRefusal == .sourceNotFound)
            let registered = await answered(
                refused(409, "connector_source_held", details: ["source": "rss", "connector_id": "c1"]))
            #expect(registered?.connectorRefusal == .sourceRegistered(connectorID: "c1"))
            #expect(registered?.ownerRefusal == nil)
            // A plugin or a key that holds a source names no registration, so it is not this refusal.
            let claimed = await answered(
                refused(409, "connector_source_held", details: ["source": "rss", "plugin": "mail"]))
            #expect(claimed != nil && claimed?.connectorRefusal == nil)
            let moved = await answered(refused(409, "instance_changed"))
            let denied = await answered(refused(403, "forbidden"))
            guard case .instanceChanged? = moved, case .forbidden? = denied else {
                Issue.record("\(String(describing: moved)), \(String(describing: denied))")
                return
            }
        }
    }

    @Test func aPluginReadsWithItsConnectorAndAnAddedMemberIsIgnored() async throws {
        let plugin = """
            {"name":"rss","title":"RSS","description":"Feeds.","mark":"lucide:rss","maker":"Acme","marfa":"0.0.90",
             "version":"1.0.0","types":["x.a"],"edge_types":[],"connector_host":null,"fingerprint":"\(String(repeating: "a", count: 64))",
             "connector":{"source":"rss","source_name":"RSS","kinds":[{"name":"feed","type":"x.a","direction":"in"}],"runs":{"on":"host"}},
             "installed_at":"2026-11-21T10:00:00.000Z","installed_by":{"kind":"robot","id":"k","name":"n"},
             "updated_at":"2026-11-21T10:00:00Z","newer":true}
            """
        let scripted = ScriptedAuthServer { _ in ok("{\"data\":[\(plugin)],\"next_cursor\":null}") }
        try await withServer(scripted) { server in
            let listed = try await server.plugins()
            #expect(listed.first?.connector?.kinds.first?.name == "feed" && listed.first?.connectorHost == nil)
            #expect(listed.first?.installedBy?.kind == .other("robot"))
            scripted.answer { _ in ok(plugin) }
            #expect(try await server.plugin(named: "rss").name == "rss")
        }
    }

    @Test func runsAndRegistrationsAreReadWithTheirPaging() async throws {
        let run = """
            {"id":"u1","connector_id":"c1","outcome":"exploded","started_at":"2026-11-21T10:00:00Z",
             "finished_at":"2026-11-21T10:00:05.250Z","summary":null,"error":null,"reported_at":"2026-11-21T10:00:06Z"}
            """
        let connector = """
            {"id":"c1","key_id":"k1","source":"rss","name":"RSS","description":null,"registered_at":"2026-11-21T10:00:00Z",
             "updated_at":"2026-11-21T10:00:00Z","last_heartbeat_at":null,"read_only_types":[],"last_run":\(run),
             "problems":{"\\u00e9":"composed","e\\u0301":"decomposed"},"hold_expires_at":null,"host_sandbox":{"mode":"strict","warning":"w"}}
            """
        let scripted = ScriptedAuthServer { request in
            request.path.hasSuffix("/runs")
                ? ok("{\"data\":[\(run)],\"next_cursor\":\"n2\"}")
                : ok(request.path == "/connectors" ? "{\"data\":[\(connector)],\"next_cursor\":null}" : connector)
        }
        try await withServer(scripted) { server in
            let page = try await server.connectorRuns(id: "c1", after: "n1", limit: 5)
            #expect(page.next == "n2" && page.runs.first?.outcome == .other("exploded"))
            #expect(scripted.requests.first?.query?.contains("limit=5") == true)
            let found = try await server.connector(id: "c1")
            #expect(found.hostSandbox?.mode == .other("strict") && found.lastRun?.summary == nil)
            // The two keys compare equal as Swift strings, so a dictionary would keep one.
            let problems = try #require(try await server.connectors().first?.problems)
            #expect(problems.map { Array($0.key.utf8) } == [[0xC3, 0xA9], [0x65, 0xCC, 0x81]])
            #expect(problems.map(\.message) == ["composed", "decomposed"] && found.problems == problems)
        }
    }

    @Test func eachRefusalCodeMapsToItsCaseAndOthersToNil() async throws {
        let cases: [(ScriptedAuthServer.Reply, ConnectorRefusal)] = [
            (refused(404, "plugin_not_found"), .pluginNotFound),
            (refused(404, "plugin_connector_not_found"), .pluginConnectorNotFound),
            (refused(404, "connector_not_found"), .connectorNotFound),
            (refused(404, "connector_host_not_found"), .connectorHostNotFound),
            (refused(404, "connector_preview_not_found"), .previewNotFound),
            (refused(409, "connector_mapping_stale", details: ["version": 4]), .mappingStale(currentVersion: 4)),
            (refused(409, "connector_paused"), .paused),
            (refused(409, "connector_previews_full", details: ["limit": 20]), .previewsFull(limit: 20)),
            (
                refused(409, "connector_sign_in_not_declared", details: ["plugin": "rss"]),
                .signInNotDeclared(plugin: "rss")
            ),
            (
                refused(409, "connector_sign_in_settings_missing", details: ["settings": ["a", "b"]]),
                .signInSettingsMissing(settings: ["a", "b"])
            ),
            (refused(409, "connector_paused", details: nil), .paused),
        ]
        let scripted = ScriptedAuthServer()
        try await withServer(scripted) { server in
            for (reply, refusal) in cases {
                scripted.answer { _ in reply }
                let error = await failure { try await server.runConnectorNow(ofPlugin: "rss") }
                #expect(error?.connectorRefusal == refusal, "\(String(describing: error))")
            }
            scripted.answer { _ in refused(409, "connector_mapping_stale") }
            #expect(
                await failure { try await server.runConnectorNow(ofPlugin: "rss") }?.connectorRefusal
                    == .mappingStale(currentVersion: nil))
            for other in [
                refused(404, "item_not_found"), refused(409, "plugin_version_older"), refused(403, "forbidden"),
                refused(400, "connector_paused"), refused(409, "instance_changed"),
            ] {
                scripted.answer { _ in other }
                let error = await failure { try await server.runConnectorNow(ofPlugin: "rss") }
                #expect(error != nil && error?.connectorRefusal == nil)
            }
        }
    }

    @Test func badInputIsRefusedBeforeAnyRequest() async throws {
        let scripted = ScriptedAuthServer { _ in ok(controlJSON) }
        try await withServer(scripted) { server in
            let long = String(repeating: "a", count: 65)
            for name in ["", "Rss", "rss_x", "-rss", "rss-", "a--b", "1rss", long, "rss/x"] {
                let error = await failure { try await server.pauseConnector(ofPlugin: name) }
                guard case .invalid? = error else {
                    Issue.record("\(name): \(String(describing: error))")
                    continue
                }
            }
            for minutes in [4, 1441, 0, -5] {
                let error = await failure { try await server.setConnectorInterval(minutes, ofPlugin: "rss") }
                guard case .invalid? = error else {
                    Issue.record("\(minutes)")
                    continue
                }
            }
            #expect(await failure { try await server.pauseConnector(ofPlugin: "rss", expecting: "nope") } != nil)
            #expect(await failure { try await server.createConnectorHost(named: "  ") } != nil)
            #expect(
                await failure { try await server.createConnectorHost(named: String(repeating: "h", count: 101)) } != nil
            )
            #expect(
                await failure { try await server.createConnectorHost(named: String(repeating: "e\u{301}", count: 60)) }
                    != nil)
            #expect(await failure { try await server.connectorHost(id: "") } != nil)
            #expect(await failure { try await server.connectorRuns(id: "c1", limit: 201) } != nil)
            #expect(await failure { try await server.deleteKeptConnectorSource("") } != nil)
            #expect(scripted.requests.isEmpty)
            // The witness: inputs at the edges go out.
            _ = try await server.setConnectorInterval(5, ofPlugin: "a")
            _ = try await server.setConnectorInterval(1440, ofPlugin: String(repeating: "a", count: 64))
            _ = try? await server.createConnectorHost(named: String(repeating: "e\u{301}", count: 50))
            #expect(scripted.requests.count == 3)
        }
    }

    @Test func anAnswerThisBuildCannotReadIsADecodingErrorThatNamesTheCall() async throws {
        let scripted = ScriptedAuthServer { _ in ok("{\"plugin\":\"rss\"}") }
        try await withServer(scripted) { server in
            let error = await failure { try await server.connectorControl(ofPlugin: "rss") }
            guard case .decoding(let message)? = error else {
                Issue.record("\(String(describing: error))")
                return
            }
            #expect(message.contains("a connector"))
            scripted.answer { _ in ok("[1]") }
            for call in [
                { _ = try await server.connectorMapping(ofPlugin: "rss") },
                { _ = try await server.mappingPreview(id: "p1", ofPlugin: "rss") },
            ] as [@Sendable () async throws -> Void] {
                guard case .decoding? = await failure(call) else {
                    Issue.record("not a decoding error")
                    continue
                }
            }
        }
    }

    @Test func aControlReadsNullsAndAnUnknownSandboxMode() async throws {
        let scripted = ScriptedAuthServer { _ in
            ok(
                controlJSON.replacingOccurrences(
                    of: "\"host_sandbox\":null", with: "\"host_sandbox\":{\"mode\":\"relaxed\",\"warning\":null}"
                )
                .replacingOccurrences(
                    of: "\"run_requested_at\":null", with: "\"run_requested_at\":\"2026-10-03T09:30:00.000Z\""
                )
                .replacingOccurrences(
                    of: "\"run_every_minutes_set\":null", with: "\"run_every_minutes_set\":45,\"newer\":[1]"))
        }
        try await withServer(scripted) { server in
            let control = try await server.connectorControl(ofPlugin: "rss")
            #expect(control.hostSandbox == .init(mode: .other("relaxed"), warning: nil))
            #expect(control.runEveryMinutesSet == 45 && control.runRequestedAt != nil && control.host == nil)
            scripted.answer { _ in ok(controlJSON) }
            let bare = try await server.connectorControl(ofPlugin: "rss")
            #expect(bare.runEveryMinutesSet == nil && bare.hostSandbox == nil && bare.runRequestedAt == nil)
        }
    }
}
