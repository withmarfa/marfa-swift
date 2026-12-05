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
                ofPlugin: name, expecting: nil, timeout: Server.defaultTimeout, watch: Self.quickWatch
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
                ofPlugin: name, expecting: nil, timeout: Server.defaultTimeout, watch: Self.quickWatch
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
            ofPlugin: name, expecting: nil, timeout: Server.defaultTimeout,
            watch: Self.quickWatch
        ) { _, _ in
            _ = try await key.startConnectorSignIn(ofPlugin: name, returningTo: "/")
            try await Task.sleep(for: .seconds(60))
            throw SignInError.canceled
        }
        #expect(outcome.isReplaced && !outcome.isSignedIn && outcome.status.state == .pending)

        try await refusedByTheProvider(own, app, plugin: name)
    }

    private static let quickWatch = SignInWatch(every: .milliseconds(200))

    // The sheet is simulated: the provider sends the browser back to the server's callback refusing the sign-in, and
    // the server's answer is followed only to the app's scheme. A release server asks only the provider the plugin
    // names (no test hook moves it), so the provider can refuse here but cannot grant.
    private static func refusedByTheProvider(_ own: OwnServer, _ app: Server, plugin name: String) async throws {
        let arrived = Mutex<(status: Int, location: String?, sheetLeft: Bool)?>(nil)
        let origin = own.url
        let outcome = try await app.signInConnector(
            ofPlugin: name, expecting: nil, timeout: Server.defaultTimeout,
            watch: Self.quickWatch
        ) { url, scheme in
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            let state = try #require(query?.first { $0.name == "state" }?.value)
            let refusal = [
                URLQueryItem(name: "state", value: state), URLQueryItem(name: "error", value: "access_denied"),
            ]
            let (status, location) = try await Callback.arrive(at: origin, refusal)
            arrived.withLock { $0 = (status, location, false) }
            if let location, let back = URL(string: location), back.scheme == scheme { return back }
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                arrived.withLock { $0?.sheetLeft = true }
                throw error
            }
            throw SignInError.canceled
        }
        let seen = try #require(arrived.withLock { $0 })
        #expect(seen.status == 400 && seen.location == nil)
        #expect(outcome.status.state == .failed && outcome.status.reason == "access_denied")
        #expect(outcome.status.id == outcome.started.id && !outcome.isSignedIn)
        try await eventually("the watch closed the sheet") { arrived.withLock { $0?.sheetLeft == true } }
        let token = try await app.connectorSettings(ofPlugin: name).settings.first { $0.name == "token" }
        #expect(token?.state == .secret(.unset))
    }

    // Reads the callback as the browser would, without following a redirect.
    private enum Callback {
        private final class Stays: NSObject, URLSessionTaskDelegate, Sendable {
            func urlSession(
                _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                newRequest request: URLRequest
            ) async -> URLRequest? { nil }
        }

        static func arrive(at origin: URL, _ query: [URLQueryItem]) async throws -> (Int, String?) {
            var address = try #require(
                URLComponents(url: origin.appending(path: "connect/oauth/callback"), resolvingAgainstBaseURL: false))
            address.queryItems = query
            var request = URLRequest(url: try #require(address.url))
            request.setValue("text/html", forHTTPHeaderField: "Accept")
            let session = URLSession(configuration: .ephemeral, delegate: Stays(), delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }
            let (_, response) = try await session.data(for: request)
            let http = try #require(response as? HTTPURLResponse)
            return (http.statusCode, http.value(forHTTPHeaderField: "Location"))
        }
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
