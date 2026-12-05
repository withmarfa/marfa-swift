import Foundation
import Synchronization
import Testing

@testable import Marfa
@testable import MarfaAPI

@Suite(
    .serialized,
    .enabled(if: OwnServer.monorepo != nil, "set MARFA_MONOREPO to a marfa checkout whose server is built"),
    .timeLimit(.minutes(5)))
struct LiveConnectorSignIn {
    private static let redirect = "com.withmarfa.marfa-swift.tests:/signed-in"
    private static let sentinel = "SENTINEL-live-secret-4b1d"

    private static func bundle(name: String, type: String) -> Data {
        Data(
            """
            { "name": "\(name)", "format": 1, "title": "Live sign-in", "description": "A plugin the live test installs.",
              "mark": "lucide:box", "maker": "Tests", "marfa": "0.0.1", "version": "1.0.0", "edge_types": [],
              "types": [ { "id": "\(type)", "description": "A thing.", "fields": { "title": { "type": "string" } } } ],
              "connector": {
                "source": "\(name)", "source_name": "Live", "runs": { "on": "host" },
                "kinds": [ { "name": "thing", "type": "\(type)", "direction": "in" } ],
                "settings": [
                  { "name": "client_id", "label": "Client ID", "kind": "text", "required": true },
                  { "name": "client_secret", "label": "Client secret", "kind": "text", "secret": true, "required": true },
                  { "name": "token", "label": "Token", "kind": "text", "secret": true, "required": false },
                  { "name": "mode", "label": "Mode", "kind": "choice", "choices": ["fast", "slow"], "default": "fast",
                    "required": false },
                  { "name": "limit", "label": "Limit", "kind": "number", "default": 20, "required": false }
                ],
                "sign_in": { "kind": "oauth2", "provider": "google", "scopes": ["openid", "email"],
                             "client_id_setting": "client_id", "client_secret_setting": "client_secret",
                             "token_setting": "token" } }
            }

            """.utf8)
    }

    @Test func settingsSecretsAndASignInWorkAgainstARealServer() async throws {
        let own = try await OwnServer.boot()
        do {
            try await inIsolatedKeychainAsync { keychain, _ async throws in
                try await Self.run(own, keychain)
            }
        } catch {
            try await own.end()
            throw error
        }
        try await own.end()
    }

    private static func run(_ own: OwnServer, _ keychain: Keychain) async throws {
        let server = own.server
        let part = UUID().uuidString.prefix(8).lowercased()
        let name = "live-\(part)"
        try await server.install(pluginBundle: bundle(name: name, type: "common.live\(part)"))

        var settings = try await server.connectorSettings(ofPlugin: name)
        #expect(settings.settings.map(\.name) == ["client_id", "client_secret", "token", "mode", "limit"])
        #expect(settings.missing == ["client_id", "client_secret"])
        #expect(settings.settings[1].state == .secret(.unset) && settings.settings[1].isSecret)
        #expect(settings.settings[3].kind == .choice(["fast", "slow"]))
        #expect(
            settings.settings[3].state == .plain(value: .string("fast"), defaultValue: .string("fast"), isSet: false))
        #expect(try await server.connectorSignIn(ofPlugin: name).state == .notStarted)
        let early = await failure { try await server.startConnectorSignIn(ofPlugin: name, returningTo: "/") }
        #expect(early?.connectorRefusal == .signInSettingsMissing(settings: ["client_id", "client_secret"]))

        let padded = await failure {
            try await server.changeConnectorSettings(["client_secret": .secret(" \(sentinel) ")], ofPlugin: name)
        }
        guard case .validation? = padded else {
            Issue.record("a padded secret was not refused: \(String(describing: padded))")
            return
        }
        #expect(!"\(padded!) \(String(reflecting: padded!))".contains(sentinel))

        settings = try await server.changeConnectorSettings(
            [
                "client_id": .text("live-client.apps.example"), "client_secret": .secret(sentinel),
                "mode": .text("slow"), "limit": .number(30),
            ], ofPlugin: name)
        #expect(settings.missing.isEmpty)
        #expect(settings.settings[1].state == .secret(.set))
        #expect(
            settings.settings[3].state == .plain(value: .string("slow"), defaultValue: .string("fast"), isSet: true))
        #expect(settings.settings[4].state == .plain(value: .integer(30), defaultValue: .integer(20), isSet: true))
        settings = try await server.changeConnectorSettings(["mode": .remove], ofPlugin: name)
        #expect(
            settings.settings[3].state == .plain(value: .string("fast"), defaultValue: .string("fast"), isSet: false))
        #expect(!String(reflecting: try await server.connectorSettings(ofPlugin: name)).contains(sentinel))

        let started = try await server.startConnectorSignIn(ofPlugin: name, returningTo: "/settings")
        // The query is form-encoded, where `+` is a space, which `URLComponents` leaves as it is.
        var form = try #require(URLComponents(url: started.url, resolvingAgainstBaseURL: false))
        form.percentEncodedQuery = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        let query = Dictionary(uniqueKeysWithValues: (form.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(started.url.host() == "accounts.google.com" && started.url.path() == "/o/oauth2/v2/auth")
        #expect(query["client_id"] == "live-client.apps.example" && query["response_type"] == "code")
        let origin = own.url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        #expect(query["redirect_uri"] == "\(origin)/connect/oauth/callback")
        #expect(query["scope"] == "openid email" && query["code_challenge_method"] == "S256")
        #expect(query["access_type"] == "offline" && query["prompt"] == "consent")
        #expect(!(query["state"] ?? "").isEmpty && !(query["code_challenge"] ?? "").isEmpty)
        #expect(abs(started.expiresAt.timeIntervalSinceNow - 600) < 60)
        let status = try await server.connectorSignIn(ofPlugin: name)
        #expect(status.state == .pending && status.id == started.id && status.reason == nil)

        let byKey = await failure { try await server.startConnectorSignIn(ofPlugin: name, returningTo: redirect) }
        guard case .validation(_, _, _, let answer)? = byKey else {
            Issue.record("a key's custom-scheme return_to was not refused: \(String(describing: byKey))")
            return
        }
        #expect(answer?.status == 400)
        let sheetByKey = await failure {
            try await server.signInConnector(
                ofPlugin: name, expecting: nil, timeout: Server.defaultTimeout, watch: SignInWatch(every: .milliseconds(200))
            ) { _, _ in throw SignInError.canceled }
        }
        #expect(sheetByKey?.fixedText.type == "app_sign_in_required")

        try await viaApp(own, keychain, plugin: name, keyStart: started.id)
        _ = try await server.removePlugin(named: name)
    }

    // The app's sign-in sends its registered redirect as `return_to`, which the server takes only from that app.
    private static func viaApp(_ own: OwnServer, _ keychain: Keychain, plugin name: String, keyStart: String)
        async throws
    {
        let authorization = try Authorization(
            server: own.url,
            client: Authorization.Client(
                name: "marfa-swift live tests", redirect: URL(string: redirect), scopes: ["core.note:read"],
                permissions: [.connectorsManage]),
            keychain: keychain, service: LiveSignIn.service)
        let credential = try await authorization.signIn(browser: LiveSignIn.browserApproval(on: own))
        let app = try Server(url: own.url, credential: credential)

        let opened = Opened()
        let closed = await failure {
            try await app.signInConnector(
                ofPlugin: name, expecting: nil, timeout: Server.defaultTimeout, watch: SignInWatch(every: .milliseconds(200))
            ) { url, scheme in
                opened.add(url, scheme)
                throw SignInError.canceled
            }
        }
        guard case .canceled? = closed else {
            Issue.record("closing a pending sign-in was not canceled: \(String(describing: closed))")
            return
        }
        #expect(opened.all.map(\.scheme) == ["com.withmarfa.marfa-swift.tests"])
        #expect(opened.all.first?.url.host() == "accounts.google.com")
        let pending = try await app.connectorSignIn(ofPlugin: name)
        #expect(pending.state == .pending && pending.id != keyStart)

        let key = own.server
        let outcome = try await app.signInConnector(
            ofPlugin: name, expecting: nil, timeout: Server.defaultTimeout, watch: SignInWatch(every: .milliseconds(200))
        ) { _, _ in
            _ = try await key.startConnectorSignIn(ofPlugin: name, returningTo: "/")
            try await Task.sleep(for: .seconds(60))
            throw SignInError.canceled
        }
        #expect(outcome.isReplaced && !outcome.isSignedIn && outcome.status.state == .pending)
    }

    private final class Opened: Sendable {
        private let list = Mutex<[(url: URL, scheme: String)]>([])
        func add(_ url: URL, _ scheme: String) { list.withLock { $0.append((url, scheme)) } }
        var all: [(url: URL, scheme: String)] { list.withLock { $0 } }
    }

    private static func failure(_ call: () async throws -> some Any) async -> MarfaError? {
        do {
            _ = try await call()
            return nil
        } catch {
            return error as? MarfaError
        }
    }
}
