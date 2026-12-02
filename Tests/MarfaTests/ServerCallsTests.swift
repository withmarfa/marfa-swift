import Foundation
import MarfaTypes
import Testing

@testable import Marfa

private let service = "com.withmarfa.marfa-swift.tests"
private let contract = ["X-Marfa-Contract": String(marfaContractVersion)]
private let json = contract.merging(["Content-Type": "application/json"]) { $1 }

private func reply(_ text: String) -> ScriptedAuthServer.Reply {
    .raw(200, Data(text.utf8), headers: json)
}

private func refused(_ status: Int, _ code: String) -> ScriptedAuthServer.Reply {
    .json(status, ["error": ["code": code, "message": "scripted \(code)"]], headers: contract)
}

/// A server signed in to `scripted` with the access token `at-1`, whose requests never leave the process.
private func signedIn(_ scripted: ScriptedAuthServer, _ keychain: Keychain) throws -> Server {
    try signedInWithAuthorization(scripted, keychain).server
}

private func signedInWithAuthorization(
    _ scripted: ScriptedAuthServer, _ keychain: Keychain
) throws -> (server: Server, authorization: Authorization) {
    let authorization = try Authorization(
        server: scripted.url, client: .init(name: "Server calls tests", scopes: ["core.note:read"]),
        keychain: keychain, service: service, transport: scripted.transport())
    try authorization.place.keep(
        KeptSignIn(
            clientId: "client-1", grantTypes: ["refresh_token"], redirect: nil, accessToken: "at-1",
            refreshToken: "rt-1", scope: "core.note:read offline_access",
            tokenEndpoint: "\(scripted.origin)/oauth/token",
            revocationEndpoint: "\(scripted.origin)/oauth/revoke"))
    return (try Server(url: scripted.url, credential: #require(try authorization.credential())), authorization)
}

private func failure(_ call: () async throws -> some Any) async -> MarfaError? {
    do {
        _ = try await call()
        return nil
    } catch {
        return error as? MarfaError
    }
}

private let versions = """
    {"data": [
      {"id": "v2", "item_id": "i1", "version": 2, "properties": {"title": "Second", "count": 3, "done": true},
       "type": "core.note", "tier": "feed", "occurred_at": "2026-10-27", "source_id": null,
       "writer": {"kind": "app", "id": "g1", "name": "Marfa"}, "created_at": "2026-10-27T14:00:00.000Z"},
      {"id": "v1", "item_id": "i1", "version": 1, "properties": {"title": "First"},
       "type": "core.note", "tier": "library", "occurred_at": "2026-10-27T09:30:00Z", "source_id": "s",
       "created_at": "2026-10-26T14:00:00.000Z"}
    ], "next_cursor": "c2"}
    """

@Suite(.timeLimit(.minutes(1)))
struct ServerCallsTests {
    @Test func aRefusalOfAServerCallCarriesTheRequestIdTheServerStampedOnIt() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let stamped = ScriptedAuthServer.Reply.json(
                404, ["error": ["code": "not_found", "message": "scripted not_found"]],
                headers: contract.merging(["X-Request-ID": "req-9"]) { $1 })
            let scripted = ScriptedAuthServer { _ in stamped }
            let server = try signedIn(scripted, keychain)
            let error = await failure { try await server.snapshots(ofItem: "i1") }
            #expect(error?.server?.requestId == "req-9", "\(String(describing: error))")
            let bare = ScriptedAuthServer { _ in refused(404, "not_found") }
            let plain = try signedIn(bare, keychain)
            let unstamped = await failure { try await plain.snapshots(ofItem: "i1") }
            #expect(unstamped?.server != nil && unstamped?.server?.requestId == nil, "\(String(describing: unstamped))")
        }
    }

    @Test func snapshotsReadOnePageWithTheCursorAndLimitSent() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in reply(versions) }
            let server = try signedIn(scripted, keychain)
            let page = try await server.snapshots(ofItem: "i1", after: "c1", limit: 2)
            let request = try #require(scripted.requests(to: "/items/i1/versions").first)
            #expect(request.method == "GET")
            #expect(request.query == "limit=2&cursor=c1")
            #expect(request.headers["Authorization"] == "Bearer at-1")
            #expect(page.next == "c2")
            #expect(page.snapshots.map(\.version) == [2, 1])
            let first = try #require(page.snapshots.first)
            #expect(first.properties["title"] == .string("Second"))
            #expect(first.properties["count"] == .integer(3))
            #expect(first.tier == .feed && page.snapshots[1].tier == .library)
            #expect(first.writer == .init(kind: .app, id: "g1", name: "Marfa"))
            #expect(page.snapshots[1].writer == nil)
            #expect(first.occurredAt?.hasTime == false)
            #expect(page.snapshots[1].occurredAt?.hasTime == true)
            #expect(first.createdAt.timeIntervalSince1970 == 1_793_109_600)
        }
    }

    @Test func theCursorAndLimitAreSentAsQueryItems() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in reply(#"{"data": [], "next_cursor": null}"#) }
            let server = try signedIn(scripted, keychain)
            let page = try await server.snapshots(ofItem: "a/b", after: "c 1&x=2+y/z", limit: 5)
            #expect(page.snapshots.isEmpty && page.next == nil)
            let request = try #require(scripted.requests.first)
            #expect(request.path == "/items/a%2Fb/versions", "an identifier is one path segment")
            #expect(request.query?.contains("+") == false, "a server reads + in a query as a space")
            let sent = URLComponents(string: "?" + (request.query ?? ""))?.queryItems ?? []
            #expect(
                sent == [URLQueryItem(name: "limit", value: "5"), URLQueryItem(name: "cursor", value: "c 1&x=2+y/z")])
        }
    }

    @Test func aSnapshotOfAnUnknownWriterKindKeepsTheKindItWasGiven() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in
                reply(
                    """
                    {"data": [{"id": "v1", "item_id": "i1", "version": 1, "properties": {}, "type": "core.note",
                     "tier": "library", "occurred_at": "2026-10-27", "source_id": null,
                     "writer": {"kind": "robot", "id": "r1", "name": "Robot"},
                     "created_at": "2026-10-27T14:00:00.000Z"}], "next_cursor": null}
                    """)
            }
            let page = try await signedIn(scripted, keychain).snapshots(ofItem: "i1")
            let writer = try #require(page.snapshots.first?.writer, "a writer of an unknown kind is still a writer")
            #expect(writer.kind == .other("robot") && writer.kind.rawValue == "robot")
            #expect(writer.id == "r1" && writer.name == "Robot")
        }
    }

    @Test func aSnapshotWithATimeThisBuildCannotReadFailsThePage() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in
                reply(versions.replacingOccurrences(of: "2026-10-26T14:00:00.000Z", with: "yesterday"))
            }
            let error = await failure { try await signedIn(scripted, keychain).snapshots(ofItem: "i1") }
            #expect(error?.code() == "decoding", "\(String(describing: error))")
        }
    }

    @Test func writerKindsReadAsTheServerNamesThem() {
        for kind in [ItemSnapshot.Writer.Kind.browser, .app, .key, .local, .other("robot")] {
            #expect(ItemSnapshot.Writer.Kind(rawValue: kind.rawValue) == kind)
        }
    }

    @Test func appsCanBuildTheValuesForPreviews() {
        let snapshot = ItemSnapshot(
            id: "v1", itemID: "i1", version: 1, type: "core.note", tier: .library, properties: ["title": "A"],
            occurredAt: nil, sourceID: nil, writer: .init(kind: .app, id: "g1", name: "Marfa"),
            createdAt: Date(timeIntervalSince1970: 0))
        let page = ItemSnapshotPage(snapshots: [snapshot], next: nil)
        #expect(page.snapshots == [snapshot])
    }

    @Test func aServerMadeFromAKeySendsTheKeyOverItsOwnConnection() async throws {
        let local = try await LocalServer.start(contract: marfaContractVersion)
        defer { local.stop() }
        let page = try await Server(url: local.url, key: "mk_plain").snapshots(ofItem: "a/b", after: "c1", limit: 3)
        #expect(page.snapshots.isEmpty && page.next == nil)
        let head = try #require(local.log.all.first)
        #expect(head.hasPrefix("GET /items/a%2Fb/versions?limit=3&cursor=c1 HTTP/1.1\r\n"), "\(head)")
        #expect(head.lowercased().contains("authorization: bearer mk_plain\r\n"), "\(head)")
    }

    @Test func aServerMadeFromAKeyIsNeverRenewed() async throws {
        let local = try await LocalServer.start(contract: marfaContractVersion) { _, _ in
            (401, "application/json", #"{"error": {"code": "unauthorized", "message": "no"}}"#)
        }
        defer { local.stop() }
        let error = await failure { try await Server(url: local.url, key: "mk_plain").snapshots(ofItem: "i1") }
        #expect(error?.code() == "unauthorized", "\(String(describing: error))")
        #expect(local.log.all.count == 1)
    }

    @Test func aServerThatNeverAnswersThrowsOnceTheTimeoutPasses() async throws {
        let local = try await LocalServer.start(contract: marfaContractVersion, holdsResponse: true)
        defer { local.stop() }
        // The server holds its answer for good, so only a timeout can end the call, and the suite's time limit
        // catches a call that never ends. The call's own timer and the session's request timeout both end it at
        // the requested time and race, so no clock-free check here tells which one, or that the time was the
        // requested one: `theRequestedTimeoutIsTheSessionsRequestTimeout` pins the session's, and the renewal test
        // below pins the timer's.
        let error = await failure {
            try await Server(url: local.url, key: "mk_plain").snapshots(ofItem: "i1", timeout: .milliseconds(500))
        }
        #expect(error?.code() == "network", "\(String(describing: error))")
    }

    @Test func theRequestedTimeoutIsTheSessionsRequestTimeout() {
        let connection = Connection(base: nil, timeout: .milliseconds(500))
        #expect(connection.session.configuration.timeoutIntervalForRequest == 0.5)
    }

    @Test func theTimeoutCoversRenewingTheTokenAndSendingAgain() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let renewal = Hold()
            defer { renewal.release() }
            let scripted = ScriptedAuthServer { request in
                request.path == "/oauth/token"
                    ? .held(
                        renewal, .json(200, ["access_token": "at-2", "refresh_token": "rt-2", "token_type": "Bearer"]))
                    : refused(401, "unauthorized")
            }
            let server = try signedIn(scripted, keychain)
            let error = await failure { try await server.snapshots(ofItem: "i1", timeout: .seconds(1)) }
            // The renewal is held for good and no request is in flight to time out, so only the call's own timer
            // can have ended it, and its message says so.
            guard case .network(let message)? = error else {
                Issue.record("expected network, got \(String(describing: error))")
                return
            }
            #expect(message.contains("did not answer within \(Duration.seconds(1))"), "\(message)")
        }
    }

    @Test func aRefusalArrivesAsAMarfaError() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in refused(404, "item_not_found") }
            let server = try signedIn(scripted, keychain)
            let error = await failure { try await server.snapshots(ofItem: "gone") }
            guard case .notFound(let code, _, _)? = error else {
                Issue.record("expected notFound, got \(String(describing: error))")
                return
            }
            #expect(code == "item_not_found")
        }
    }

    @Test func aServerNamingNoContractIsRefused() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in .raw(200, Data("{}".utf8), headers: [:]) }
            let server = try signedIn(scripted, keychain)
            let error = await failure { try await server.snapshots(ofItem: "i1") }
            #expect(error?.code() == "contract_mismatch", "\(String(describing: error))")
        }
    }

    @Test func aRefusedAccessTokenIsRenewedOnceAndTheCallSentAgain() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            scripted.answer { request in
                switch (request.path, request.headers["Authorization"]) {
                case ("/oauth/token", _):
                    .json(200, ["access_token": "at-2", "refresh_token": "rt-2", "token_type": "Bearer"])
                case (_, "Bearer at-2"): reply(#"{"data": [], "next_cursor": null}"#)
                default: refused(401, "unauthorized")
                }
            }
            let server = try signedIn(scripted, keychain)
            let page = try await server.snapshots(ofItem: "i1")
            #expect(page.snapshots.isEmpty)
            #expect(
                scripted.requests(to: "/items/i1/versions").map { $0.headers["Authorization"] } == [
                    "Bearer at-1", "Bearer at-2",
                ])
        }
    }

    @Test func aRedirectIsNeverFollowed() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in
                .raw(302, Data(), headers: ["Location": "https://elsewhere.example/items"])
            }
            let server = try signedIn(scripted, keychain)
            let error = await failure { try await server.snapshots(ofItem: "i1") }
            #expect(error?.code() == "redirect", "\(String(describing: error))")
            #expect(scripted.requests.count == 1)
        }
    }

    @Test func anOfflineDeviceThrowsNoConnection() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in .failure(.notConnectedToInternet) }
            let server = try signedIn(scripted, keychain)
            let error = await failure { try await server.snapshots(ofItem: "i1") }
            #expect(error?.code() == "no_connection", "\(String(describing: error))")
        }
    }

    @Test func aTypeIconIsSetAndClearedAndTheAnswerIsTheIconNow() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { request in
                request.method == "PUT"
                    ? reply(#"{"id": "t", "version": 0, "fields": {}, "display_hints": {"icon": "lucide:book-open"}}"#)
                    : reply(#"{"id": "t", "version": 0, "fields": {}}"#)
            }
            let server = try signedIn(scripted, keychain)
            let set = try await server.setTypeIcon("lucide:book-open", ofType: "app.x.t", expecting: "inst")
            #expect(set == "lucide:book-open")
            let put = try #require(scripted.requests.first)
            #expect(put.method == "PUT" && put.path == "/types/app.x.t/icon")
            #expect(put.json["icon"] as? String == "lucide:book-open")
            #expect(put.headers["X-Marfa-Instance-Id"] == "inst")
            let cleared = try await server.setTypeIcon(nil, ofType: "app.x.t")
            #expect(cleared == nil)
            #expect(scripted.requests.last?.method == "DELETE")
        }
    }

    @Test func anIconTheServerRefusesIsAValidationError() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in refused(400, "invalid_schema") }
            let server = try signedIn(scripted, keychain)
            let error = await failure { try await server.setTypeIcon("book-open", ofType: "t") }
            guard case .validation("invalid_schema", _, _, _)? = error else {
                Issue.record("expected validation, got \(String(describing: error))")
                return
            }
        }
    }

    private static let openHealth = """
        {"status": "ok", "claimed": true,
         "components": {"database": {"status": "ok", "latency_ms": 1}, "database_write": {"status": "ok", "latency_ms": 4},
                        "disk": {"status": "ok"}, "blob_storage": {"status": "ok"}},
         "backups": {"status": "off", "reason": "no_backup_destination"}}
        """

    private static let fullHealth = """
        {"status": "degraded", "claimed": false, "version": "0.0.89", "placement": {"region": "eu"},
         "components": {"database": {"status": "ok", "latency_ms": 1}, "database_write": {"status": "ok", "latency_ms": 4},
                        "disk": {"status": "degraded", "error": "2 GB free"}, "blob_storage": {"status": "ok"}},
         "backups": {"status": "failing", "reason": "destination_unusable", "destination": "bucket",
                     "last_backup": "20261109T101530.250Z.json", "last_backup_at": "2026-11-09T10:15:30.250Z",
                     "failures": 3, "last_error": "refused", "last_failed_at": "2026-11-10T08:00:00.000Z",
                     "copies_waiting": 2, "last_backup_files_waiting": null, "store_error": "no route",
                     "damaged_parts": 0},
         "housekeeping": {"failed": [{"name": "trash-purge", "at": "2026-11-10T08:00:00.000Z", "error": "locked"}],
                          "unreadable_settings": ["backup_path"],
                          "held": {"reason": "clock_ahead", "clock_at": "2026-12-01T00:00:00.000Z",
                                   "trusted_at": "2026-11-10T00:00:00.000Z", "ends_at": "2026-12-08T00:00:00.000Z"}}}
        """

    @Test func healthReadsTheOpenFieldsAndLeavesWhatNeedsInstanceReadEmpty() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in reply(Self.openHealth) }
            let server = try signedIn(scripted, keychain)
            let health = try await server.health()
            let request = try #require(scripted.requests(to: "/health").first)
            #expect(request.method == "GET")
            #expect(request.headers["X-Marfa-Contract"] == nil, "a read of /health names no contract")
            #expect(health.status == .ok && health.claimed == true)
            #expect(health.components.database == .init(status: .ok, latencyMs: 1))
            #expect(health.components.databaseWrite.latencyMs == 4)
            #expect(health.components.disk == .init(status: .ok) && health.components.blobStorage.status == .ok)
            #expect(health.backups.status == .off && health.backups.reason == .noBackupDestination)
            #expect(health.backups.lastBackupAt == nil && health.backups.failures == nil)
            #expect(health.housekeeping == nil && health.version == nil && health.placement == nil)
        }
    }

    @Test func healthReadsTheDetailAKeyHoldingInstanceReadGets() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in reply(Self.fullHealth) }
            let server = try signedIn(scripted, keychain)
            let health = try await server.health()
            let request = try #require(scripted.requests(to: "/health").first)
            #expect(request.headers["Authorization"] == "Bearer at-1", "the credential is sent for the detail")
            #expect(health.status == .degraded && health.claimed == false && health.version == "0.0.89")
            #expect(health.placement == .init(region: "eu"))
            #expect(health.components.disk == .init(status: .degraded, error: "2 GB free"))
            let backups = health.backups
            #expect(backups.status == .failing && backups.reason == .destinationUnusable)
            #expect(backups.destination == .bucket && backups.failures == 3 && backups.copiesWaiting == 2)
            #expect(backups.lastBackupFilesWaiting == nil && backups.storeError == "no route")
            #expect(backups.lastBackupAt?.timeIntervalSince1970 == 1_794_219_330.25)
            let housekeeping = try #require(health.housekeeping)
            #expect(housekeeping.failed?.map(\.name) == ["trash-purge"])
            #expect(housekeeping.failed?.first?.error == "locked")
            #expect(housekeeping.unreadableSettings == ["backup_path"])
            #expect(housekeeping.held?.reason == .clockAhead && housekeeping.held?.endsAt != nil)
        }
    }

    @Test func healthWithATokenTheServerNoLongerAcceptsIsTheOpenFieldsAndRenewsNothing() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            // The server reads an expired or unknown token on /health as no token: 200 with only the open fields.
            let scripted = ScriptedAuthServer { _ in reply(Self.openHealth) }
            let health = try await signedIn(scripted, keychain).health()
            let request = try #require(scripted.requests(to: "/health").first)
            #expect(request.headers["Authorization"] == "Bearer at-1", "the token goes, though the server ignores it")
            #expect(health.housekeeping == nil && health.version == nil && health.placement == nil)
            #expect(health.backups.lastBackup == nil && health.backups.failures == nil)
            #expect(health.backups.storeError == nil)
            #expect(health.components.database.error == nil)
            #expect(scripted.requests(to: "/oauth/token").isEmpty, "health never renews the sign-in")
        }
    }

    @Test func healthOfAServerWhoseSignInHasEndedSendsNoTokenAndReadsTheOpenFields() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in reply(Self.openHealth) }
            let (server, authorization) = try signedInWithAuthorization(scripted, keychain)
            try authorization.place.drop()

            // The witness: a call that needs the sign-in is still refused as signed out.
            let other = await failure { try await server.snapshots(ofItem: "i1") }
            guard case .signedOut? = other else {
                Issue.record("expected signed out, got \(String(describing: other))")
                return
            }

            let health = try await server.health()
            let request = try #require(scripted.requests(to: "/health").first)
            #expect(request.headers["Authorization"] == nil, "no token is sent once the sign-in has ended")
            #expect(health.status == .ok && health.housekeeping == nil)
        }
    }

    @Test func healthKeepsAStatusOrReasonThisBuildDoesNotKnow() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let paused = Self.openHealth.replacingOccurrences(
                of: "\"status\": \"ok\", \"claimed\"", with: "\"status\": \"paused\", \"claimed\"")
            let text = paused.replacingOccurrences(of: "no_backup_destination", with: "somewhere_new")
            let scripted = ScriptedAuthServer { _ in reply(text) }
            let health = try await signedIn(scripted, keychain).health()
            #expect(health.status == .other("paused"))
            #expect(health.backups.reason == .other("somewhere_new"))
        }
    }

    @Test func healthOfAnInstanceThatIsDownIsTheReportItAnsweredWith503() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let down = Self.openHealth
                .replacingOccurrences(of: "\"status\": \"ok\", \"claimed\"", with: "\"status\": \"down\", \"claimed\"")
                .replacingOccurrences(
                    of: "\"database_write\": {\"status\": \"ok\"", with: "\"database_write\": {\"status\": \"down\"")
            let scripted = ScriptedAuthServer { _ in .raw(503, Data(down.utf8), headers: json) }
            let health = try await signedIn(scripted, keychain).health()
            #expect(health.status == .down && health.components.databaseWrite.status == .down)
            #expect(health.components.database.status == .ok)
        }
    }

    @Test func aRefusalOfHealthStaysARefusalAndIsNeverReadAsAReport() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let envelope = ScriptedAuthServer { _ in refused(503, "unavailable") }
            let first = await failure { try await signedIn(envelope, keychain).health() }
            guard case .server(let status, let code, _, _, _)? = first else {
                Issue.record("expected a server refusal, got \(String(describing: first))")
                return
            }
            #expect(status == 503 && code == "unavailable")

            // A 503 from something in front of the server names no contract, whatever its body says.
            let proxy = ScriptedAuthServer { _ in .raw(503, Data(Self.openHealth.utf8)) }
            let second = await failure { try await signedIn(proxy, keychain).health() }
            guard case .unnamed(let proxied, _, _)? = second else {
                Issue.record("expected an unnamed answer, got \(String(describing: second))")
                return
            }
            #expect(proxied == 503)

            let garbled = ScriptedAuthServer { _ in reply("{\"status\": \"ok\"}") }
            let third = await failure { try await signedIn(garbled, keychain).health() }
            guard case .decoding? = third else {
                Issue.record("expected a decoding failure, got \(String(describing: third))")
                return
            }
        }
    }
}
