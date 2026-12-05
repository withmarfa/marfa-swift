import Foundation
import Testing

@testable import Marfa
@testable import MarfaAPI

private let contract = ["X-Marfa-Contract": String(marfaContractVersion)]
private let instance = "01a1011b-b5e5-7be6-8f3b-77492475b5a4"
private let service = "com.withmarfa.marfa-swift.tests"
private let sentinel = "SENTINEL-7f3a-secret-value"

private func ok(_ text: String) -> ScriptedAuthServer.Reply {
    .raw(200, Data(text.utf8), headers: contract)
}

private func refused(_ status: Int, _ code: String, message: String? = nil, details: [String: any Sendable]? = nil)
    -> ScriptedAuthServer.Reply
{
    var error: [String: any Sendable] = ["code": code, "message": message ?? "scripted \(code)"]
    if let details { error["details"] = details }
    return .json(status, ["error": error], headers: contract)
}

private let settingsJSON = """
    {"plugin":"rss","settings":[
      {"name":"feed_url","label":"Feed","kind":"text","choices":null,"secret":false,"required":true,"default":null,
       "value":"https://example.com/feed.xml","set":true,"unreadable":false},
      {"name":"limit","label":"Limit","kind":"number","choices":null,"secret":false,"required":false,"default":20,
       "value":20,"set":false,"unreadable":false},
      {"name":"full","label":"Full text","kind":"boolean","choices":null,"secret":false,"required":false,
       "default":false,"value":true,"set":true,"unreadable":false},
      {"name":"mode","label":"Mode","kind":"choice","choices":["fast","slow"],"secret":false,"required":false,
       "default":"fast","value":"fast","set":false,"unreadable":false},
      {"name":"token","label":"Token","kind":"text","choices":null,"secret":true,"required":true,"default":null,
       "value":null,"set":true,"unreadable":false},
      {"name":"old_token","label":"Old token","kind":"text","choices":null,"secret":true,"required":false,
       "default":null,"value":null,"set":false,"unreadable":true},
      {"name":"spare","label":"Spare","kind":"text","choices":null,"secret":true,"required":true,"default":null,
       "value":null,"set":false,"unreadable":false}
    ],"missing":["spare"]}
    """

private func withServer(_ scripted: ScriptedAuthServer, _ body: @Sendable (Server) async throws -> Void) async throws {
    try await inIsolatedKeychainAsync { keychain, _ async throws in
        let authorization = try Authorization(
            server: scripted.url, client: .init(name: "Connector tests", scopes: ["connectors.manage"]),
            keychain: keychain, service: service, transport: scripted.transport())
        try authorization.place.keep(
            KeptSignIn(
                clientId: "client-1", grantTypes: ["refresh_token"], redirect: nil, accessToken: "at-1",
                refreshToken: "rt-1", scope: "connectors.manage offline_access",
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

// Every way the package turns a value into text: interpolation, `debugPrint`, `dump` and an error's own texts.
private func shown(_ value: Any) -> String {
    var dumped = ""
    dump(value, to: &dumped)
    var texts = ["\(value)", String(reflecting: value), dumped]
    if let error = value as? MarfaError {
        texts += [
            error.localizedDescription, error.errorDescription ?? "", "\(error.fixedText)",
            error.fixedText.sentence, error.fixedText.code,
        ]
    }
    return texts.joined(separator: "\n")
}

@Suite(.timeLimit(.minutes(1)))
struct ConnectorSettingsTests {
    @Test func theSettingsReadInOrderWithEachKindAndState() async throws {
        let scripted = ScriptedAuthServer { _ in ok(settingsJSON) }
        try await withServer(scripted) { server in
            let read = try await server.connectorSettings(ofPlugin: "rss")
            let request = try #require(scripted.requests.first)
            #expect(request.method == "GET" && request.path == "/plugins/rss/connector/settings")
            #expect(request.headers["Authorization"] == "Bearer at-1")
            #expect(request.headers["X-Marfa-Instance-Id"] == nil && request.body.isEmpty)

            #expect(read.plugin == "rss" && read.missing == ["spare"])
            #expect(read.settings.map(\.name) == ["feed_url", "limit", "full", "mode", "token", "old_token", "spare"])
            let feed = read.settings[0]
            #expect(feed.label == "Feed" && feed.kind == .text && feed.isRequired && !feed.isSecret)
            #expect(
                feed.state == .plain(value: .string("https://example.com/feed.xml"), defaultValue: nil, isSet: true))
            #expect(read.settings[1].kind == .number)
            #expect(read.settings[1].state == .plain(value: .integer(20), defaultValue: .integer(20), isSet: false))
            #expect(read.settings[2].kind == .boolean)
            #expect(read.settings[2].state == .plain(value: .bool(true), defaultValue: .bool(false), isSet: true))
            #expect(read.settings[3].kind == .choice(["fast", "slow"]))
            #expect(read.settings[4].state == .secret(.set) && read.settings[4].isSecret)
            #expect(read.settings[5].state == .secret(.unreadable))
            #expect(read.settings[6].state == .secret(.unset) && read.settings[6].isRequired)
        }
    }

    // The witness: the same sentinel on a setting that is no secret is shown, so the check would see it.
    @Test func aSecretHoldsNoValueEvenWhenTheAnswerCarriesOne() async throws {
        let scripted = ScriptedAuthServer { _ in
            ok(
                """
                {"plugin":"rss","settings":[
                  {"name":"token","label":"Token","kind":"text","choices":null,"secret":true,"required":true,
                   "default":"\(sentinel)-default","value":"\(sentinel)","set":true,"unreadable":false},
                  {"name":"note","label":"Note","kind":"text","choices":null,"secret":false,"required":false,
                   "default":null,"value":"\(sentinel)-plain","set":true,"unreadable":false}
                ],"missing":[]}
                """)
        }
        try await withServer(scripted) { server in
            let read = try await server.connectorSettings(ofPlugin: "rss")
            #expect(read.settings[0].state == .secret(.set))
            let secret = shown(read.settings[0])
            #expect(!secret.contains(sentinel), "\(secret)")
            #expect(!shown(read).replacingOccurrences(of: "\(sentinel)-plain", with: "").contains(sentinel))
            #expect(shown(read.settings[1]).contains("\(sentinel)-plain"))
        }
    }

    @Test func aChangeSendsEachValueAsTypedAndAnswersTheSettingsAfter() async throws {
        let scripted = ScriptedAuthServer { _ in ok(settingsJSON) }
        try await withServer(scripted) { server in
            let after = try await server.changeConnectorSettings(
                [
                    "feed_url": .text("https://example.com/other.xml"), "limit": .number(30), "ratio": .number(0.5),
                    "full": .boolean(false), "mode": .text("slow"), "token": .secret(sentinel), "old_token": .remove,
                ], ofPlugin: "rss", expecting: instance)
            let request = try #require(scripted.requests.first)
            #expect(request.method == "PATCH" && request.path == "/plugins/rss/connector/settings")
            #expect(request.headers["X-Marfa-Instance-Id"] == instance)
            #expect(request.headers["Content-Type"] == "application/json")
            #expect(
                String(decoding: request.body, as: UTF8.self)
                    == "{\"feed_url\":\"https://example.com/other.xml\",\"full\":false,\"limit\":30,"
                    + "\"mode\":\"slow\",\"old_token\":null,\"ratio\":0.5,\"token\":\"\(sentinel)\"}")
            #expect(after.settings.count == 7 && after.missing == ["spare"])

            _ = try await server.changeConnectorSettings(["limit": .remove], ofPlugin: "rss")
            #expect(scripted.requests.last?.headers["X-Marfa-Instance-Id"] == nil)
            #expect(String(decoding: scripted.requests.last?.body ?? Data(), as: UTF8.self) == "{\"limit\":null}")
        }
    }

    @Test func aChangeShowsNoSecretInAnyDescription() {
        let changes: [String: ConnectorSettingChange] = ["token": .secret(sentinel), "mode": .text("slow")]
        for value in [changes["token"] as Any, changes as Any, Array(changes.values) as Any] {
            #expect(!shown(value).contains(sentinel), "\(shown(value))")
        }
        #expect(shown(ConnectorSettingChange.text(sentinel)).contains(sentinel))
        #expect(ConnectorSettingChange.secret(sentinel) != .secret("another"))
    }

    // Each refusal echoes the secret, as no Marfa server does, to show the package removes it whatever answers.
    @Test(arguments: [
        refused(
            400, "validation_error", message: "token \(sentinel) has white space",
            details: ["errors": [["path": "token", "message": "bad \(sentinel)"]]]),
        refused(503, "write_contention", message: "busy with \(sentinel)"),
        .raw(502, Data("<html>proxy saw \(sentinel)</html>".utf8)),
        .raw(302, Data(), headers: ["Location": "https://elsewhere.example/?v=\(sentinel)"]),
    ])
    func aRefusedChangeShowsTheSecretNowhere(_ reply: ScriptedAuthServer.Reply) async throws {
        let scripted = ScriptedAuthServer { _ in reply }
        try await withServer(scripted) { server in
            let error = await failure {
                try await server.changeConnectorSettings(
                    ["token": .secret(sentinel), "feed_url": .text("https://example.com/a")], ofPlugin: "rss")
            }
            let refusal = try #require(error)
            #expect(!shown(refusal).contains(sentinel), "\(shown(refusal))")
            #expect(String(decoding: try #require(scripted.requests.first).body, as: UTF8.self).contains(sentinel))
        }
    }

    @Test func aRefusalKeepsWhatItSaysOtherThanTheSecret() async throws {
        let scripted = ScriptedAuthServer { _ in
            refused(
                400, "validation_error", message: "token \(sentinel) has white space",
                details: ["errors": [["path": "token", "message": "padded"]]])
        }
        try await withServer(scripted) { server in
            let error = await failure {
                try await server.changeConnectorSettings(["token": .secret(sentinel)], ofPlugin: "rss")
            }
            guard case .validation(let code, let message, _, let answer)? = error else {
                Issue.record("expected validation, got \(String(describing: error))")
                return
            }
            #expect(code == "validation_error" && message.hasPrefix("token ") && message.hasSuffix(" has white space"))
            #expect(answer?.status == 400 && answer?.details?.object?["errors"]?.array?.count == 1)
        }
        let plain = ScriptedAuthServer { _ in refused(400, "validation_error", message: "mode \(sentinel) is no choice")
        }
        try await withServer(plain) { server in
            let error = await failure {
                try await server.changeConnectorSettings(["mode": .text(sentinel)], ofPlugin: "rss")
            }
            let refusal = try #require(error)
            #expect(shown(refusal).contains(sentinel))
        }
    }

    @Test func anUnknownKindAndAnAddedMemberStillRead() async throws {
        let scripted = ScriptedAuthServer { _ in
            ok(
                """
                {"plugin":"rss","settings":[
                  {"name":"feeds","label":"Feeds","kind":"lines","choices":null,"secret":false,"required":false,
                   "default":null,"value":"a\\nb","set":true,"unreadable":false,"multiline":true,"rows":4}
                ],"missing":[],"added":{"x":1}}
                """)
        }
        try await withServer(scripted) { server in
            let read = try await server.connectorSettings(ofPlugin: "rss")
            #expect(read.settings.first?.kind == .other("lines"))
            #expect(read.settings.first?.state == .plain(value: .string("a\nb"), defaultValue: nil, isSet: true))
        }
    }

    @Test func eachRefusalOfTheSettingsDoorsReadsAsItsCase() async throws {
        let cases: [(ScriptedAuthServer.Reply, ConnectorRefusal?)] = [
            (refused(404, "plugin_not_found"), .pluginNotFound),
            (refused(404, "connector_not_found", details: ["plugin": "rss"]), .connectorNotFound),
            (refused(403, "forbidden", details: ["required_scope": "connectors.manage"]), nil),
        ]
        for (reply, refusal) in cases {
            let scripted = ScriptedAuthServer { _ in reply }
            try await withServer(scripted) { server in
                let read = await failure { try await server.connectorSettings(ofPlugin: "rss") }
                let change = await failure { try await server.changeConnectorSettings(["a": .remove], ofPlugin: "rss") }
                #expect(read?.connectorRefusal == refusal && change?.connectorRefusal == refusal)
                if refusal == nil { #expect(read?.code() == "forbidden") }
            }
        }
    }

    @Test func aBadNameOrValueIsRefusedBeforeAnyRequest() async throws {
        let scripted = ScriptedAuthServer { _ in ok(settingsJSON) }
        try await withServer(scripted) { server in
            for error in [
                await failure { try await server.connectorSettings(ofPlugin: "Not A Name") },
                await failure { try await server.changeConnectorSettings(["a": .remove], ofPlugin: "../x") },
                await failure { try await server.changeConnectorSettings(["a": .number(.nan)], ofPlugin: "rss") },
                await failure {
                    try await server.changeConnectorSettings(["a": .remove], ofPlugin: "rss", expecting: "nope")
                },
            ] {
                guard case .invalid? = error else {
                    Issue.record("expected invalid, got \(String(describing: error))")
                    continue
                }
            }
            #expect(scripted.requests.isEmpty)
        }
    }
}
