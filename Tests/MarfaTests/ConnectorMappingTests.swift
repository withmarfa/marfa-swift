import Foundation
import Testing

@testable import Marfa
@testable import MarfaAPI

private let contract = ["X-Marfa-Contract": String(marfaContractVersion)]
private let service = "com.withmarfa.marfa-swift.tests"

private func ok(_ text: String, status: Int = 200) -> ScriptedAuthServer.Reply {
    .raw(status, Data(text.utf8), headers: contract)
}

private func withServer(_ scripted: ScriptedAuthServer, _ body: @Sendable (Server) async throws -> Void) async throws {
    try await inIsolatedKeychainAsync { keychain, _ async throws in
        let authorization = try Authorization(
            server: scripted.url, client: .init(name: "Mapping tests", scopes: ["connectors:manage"]),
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

// Members a newer server could add at each level, and entries in forms this build does not read.
private let mappingJSON = """
    {"version":3,"future_mapping":{"a":[1,2]},
     "kinds":{
      "feed":{"enabled":true,"target_type":"x.entry","tier":"library","status_overrides":{"read":"done"},
              "fields":{"title":{"from":"title"},"body":{"template":"{{ a }}"},"kind":{"fixed":null},
                        "odd":{"from":"x","transform":"upper"},"newer":{"computed":1}},
              "tags":{"field":"labels"},"favorite":false,"owner_items":true,"future_kind":{"deep":[true,null]}},
      "other":{"tier":"vault","tags":{"regex":"x"},"fields":{}}
     },
     "rewrites":[{"number":2,"version":3,"kinds":["feed"],"from":{"feed":["x.old"]},"requested_at":"2026-11-21T10:00:00.000Z","added":1}]}
    """

// Member order carries no meaning, so equal objects compare by sorted members.
private func canonical(_ value: JSONValue) -> JSONValue {
    switch value {
    case .object(let object):
        .object(
            JSONObject(
                members: object.members.sorted { $0.key < $1.key }.map {
                    .init(key: $0.key, value: canonical($0.value))
                }))
    case .array(let values): .array(values.map(canonical))
    default: value
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ConnectorMappingTests {
    @Test func aMappingRoundTripsKeepingWhatThisBuildDoesNotKnow() async throws {
        let scripted = ScriptedAuthServer { _ in ok(mappingJSON) }
        try await withServer(scripted) { server in
            var mapping = try await server.connectorMapping(ofPlugin: "rss")
            #expect(mapping.version == 3 && mapping.rewrites.first?.number == 2)
            #expect(mapping.rewrites.first?.from == ["feed": ["x.old"]])
            let feed = try #require(mapping.kinds["feed"])
            #expect(feed.tags == .field("labels") && feed.ownerItems == true && feed.favorite == false)
            #expect(feed.fields?["title"] == .from("title") && feed.fields?["kind"] == .fixed(.null))
            #expect(feed.fields?["odd"] == .other(["from": "x", "transform": "upper"]))
            #expect(
                mapping.kinds["other"]?.tier == .other("vault")
                    && mapping.kinds["other"]?.tags == .other(["regex": "x"]))

            mapping.kinds["feed"]?.enabled = false
            try await server.saveConnectorMapping(
                mapping, ofPlugin: "rss", expecting: "01a1011b-b5e5-7be6-8f3b-77492475b5a4")
            let sent = try #require(scripted.requests.last)
            #expect(sent.method == "PUT" && sent.path == "/plugins/rss/connector/mapping")
            #expect(sent.headers["X-Marfa-Instance-Id"] == "01a1011b-b5e5-7be6-8f3b-77492475b5a4")
            let body = try #require(try JSONValue(json: String(decoding: sent.body, as: UTF8.self)).object)
            #expect(body["rewrites"] == nil && body["version"] == .integer(3))
            #expect(body["future_mapping"] == nil)
            #expect(Set(body.members.map(\.key)) == ["version", "kinds"])
            let kinds = try #require(body["kinds"]?.object)
            let expected = try #require(try JSONValue(json: mappingJSON).object?["kinds"]?.object)
            #expect(kinds["other"].map(canonical) == expected["other"].map(canonical))
            var feedBody = try #require(kinds["feed"]?.object)
            #expect(feedBody["enabled"] == .bool(false))
            feedBody["enabled"] = .bool(true)
            let unchanged = try #require(expected["feed"]?.object)
            #expect(canonical(.object(feedBody)) == canonical(.object(unchanged)))
        }
    }

    @Test func keysEqualUnderUnicodeNormalizationAreKeptBytesForByteNotTrapped() async throws {
        let composed = "\u{00e9}"
        let decomposed = "e\u{0301}"
        let json =
            "{\"version\":1,\"kinds\":{\"feed\":{\"enabled\":true,"
            + "\"status_overrides\":{\"\(composed)\":\"a\",\"\(decomposed)\":\"b\"},"
            + "\"fields\":{\"\(composed)\":{\"from\":\"x\"},\"\(decomposed)\":{\"from\":\"y\"}}},"
            + "\"fine\":{\"status_overrides\":{\"a\":\"b\"},\"fields\":{\"t\":{\"from\":\"t\"}}}},\"rewrites\":[]}"
        let scripted = ScriptedAuthServer { _ in ok(json) }
        try await withServer(scripted) { server in
            let mapping = try await server.connectorMapping(ofPlugin: "rss")
            let feed = try #require(mapping.kinds["feed"])
            #expect(feed.statusOverrides == nil && feed.fields == nil)
            #expect(feed.unknownMembers.members.map(\.key) == ["status_overrides", "fields"])
            #expect(feed.enabled == true)
            #expect(mapping.kinds["fine"]?.statusOverrides == ["a": "b"] && mapping.kinds["fine"]?.fields != nil)

            try await server.saveConnectorMapping(mapping, ofPlugin: "rss")
            let sent = try #require(scripted.requests.last)
            let body = try #require(try JSONValue(json: String(decoding: sent.body, as: UTF8.self)).object)
            let kinds = try #require(body["kinds"]?.object)
            let expected = try #require(try JSONValue(json: json).object?["kinds"]?.object)
            #expect(kinds["feed"].map(canonical) == expected["feed"].map(canonical))
            let overrides = try #require(kinds["feed"]?.object?["status_overrides"]?.object)
            #expect(overrides.members.map { Array($0.key.utf8) } == [composed, decomposed].map { Array($0.utf8) })
        }
    }

    @Test func kindNamesEqualUnderNormalizationAreAnUnreadableAnswerNotATrap() async throws {
        let json = "{\"version\":1,\"kinds\":{\"\u{00e9}\":{},\"e\u{0301}\":{}},\"rewrites\":[]}"
        let scripted = ScriptedAuthServer { _ in ok(json) }
        try await withServer(scripted) { server in
            do {
                _ = try await server.connectorMapping(ofPlugin: "rss")
                Issue.record("a mapping with colliding kind names was read")
            } catch {
                guard case .decoding? = error as? MarfaError else {
                    Issue.record("\(error)")
                    return
                }
            }
        }
    }

    @Test func aStaleSaveIsToldApartWithTheCurrentVersion() async throws {
        let scripted = ScriptedAuthServer { _ in
            let details: [String: any Sendable] = ["version": 5]
            let error: [String: any Sendable] = ["code": "connector_mapping_stale", "message": "m", "details": details]
            return .json(409, ["error": error], headers: contract)
        }
        try await withServer(scripted) { server in
            do {
                try await server.saveConnectorMapping(.init(version: 1, kinds: [:]), ofPlugin: "rss")
                Issue.record("a stale save was taken")
            } catch {
                #expect((error as? MarfaError)?.connectorRefusal == .mappingStale(currentVersion: 5))
            }
        }
    }

    @Test func aRewriteSendsItsOptionsAndAReadsTheCountWithOrWithoutANumber() async throws {
        let scripted = ScriptedAuthServer { _ in
            ok(
                "{\"dry_run\":true,\"version\":3,\"kinds\":{\"feed\":{\"target_type\":\"x.entry\",\"count\":7}},\"more\":0}"
            )
        }
        try await withServer(scripted) { server in
            let dry = try await server.rewriteConnectorItems(ofPlugin: "rss", kinds: ["feed"], dryRun: true)
            #expect(dry.isDryRun && dry.number == nil && dry.kinds["feed"]?.count == 7)
            #expect(scripted.requests.last?.path == "/plugins/rss/connector/mapping/rewrite")
            #expect(scripted.requests.last?.json as NSDictionary? == ["dry_run": true, "kinds": ["feed"]])
            scripted.answer { _ in ok("{\"dry_run\":false,\"number\":4,\"version\":3,\"kinds\":{}}") }
            let real = try await server.rewriteConnectorItems(ofPlugin: "rss", dryRun: false)
            #expect(real.number == 4 && scripted.requests.last?.json as NSDictionary? == ["dry_run": false])
        }
    }

    @Test func previewsReadPendingNullsAndKeepNestedPropertiesExactly() async throws {
        let pending = """
            {"id":"p1","kind":"feed","item_id":null,"mapping":null,"status":"pending","result":null,"error":null,
             "created_at":"2026-11-21T10:00:00.000Z","expires_at":"2026-11-21T10:10:00.000Z","answered_at":null}
            """
        let ready = """
            {"id":"p2","kind":"feed","item_id":"i1","mapping":{"enabled":true,"future":1},"status":"archived",
             "result":{"type":"x.entry","properties":{"z":1,"a":{"deep":[1.5,null,{"k":"v"}]},"s":"é"},"title":"T",
                       "tags":["a"],"source_item":null,"extra":1},
             "error":null,"created_at":"2026-11-21T10:00:00Z","expires_at":"2026-11-21T10:10:00Z",
             "answered_at":"2026-11-21T10:00:03.500Z"}
            """
        let scripted = ScriptedAuthServer { request in
            switch (request.method, request.path) {
            case ("POST", _): ok(pending, status: 201)
            case ("GET", "/plugins/rss/connector/previews"): ok("{\"data\":[\(pending),\(ready)],\"next_cursor\":null}")
            default: ok(ready)
            }
        }
        try await withServer(scripted) { server in
            let created = try await server.createMappingPreview(
                ofPlugin: "rss", kind: "feed", itemID: "i1", mapping: .init(enabled: true, tags: .omit))
            #expect(
                created.status == .pending && created.result == nil && created.mapping == nil && created.itemID == nil)
            let sent = try #require(scripted.requests.last)
            #expect(
                sent.json as NSDictionary == [
                    "kind": "feed", "item_id": "i1", "mapping": ["enabled": true, "tags": "none"],
                ])
            let listed = try await server.mappingPreviews(ofPlugin: "rss", status: .ready)
            #expect(scripted.requests.last?.query == "status=ready" && listed.count == 2)
            let preview = try await server.mappingPreview(id: "p2", ofPlugin: "rss")
            #expect(scripted.requests.last?.path == "/plugins/rss/connector/previews/p2")
            #expect(preview.status == .other("archived") && preview.answeredAt != nil)
            #expect(preview.mapping?.unknownMembers == ["future": 1])
            let result = try #require(preview.result)
            #expect(result.title == "T" && result.tags == ["a"] && result.sourceItem == nil)
            #expect(result.properties.keys == ["z", "a", "s"])
            let nested = try JSONValue(json: "{\"deep\":[1.5,null,{\"k\":\"v\"}]}")
            #expect(result.properties["a"] == nested)
        }
    }
}
