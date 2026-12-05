import AuthenticationServices
import Foundation
import Synchronization
import Testing

@testable import Marfa
@testable import MarfaAPI

private let contract = ["X-Marfa-Contract": String(marfaContractVersion)]
private let instance = "01a1011b-b5e5-7be6-8f3b-77492475b5a4"
private let service = "com.withmarfa.marfa-swift.tests"
private let redirect = "so.marfa.tests:/connectors/Signed-In"
private let provider = "https://accounts.google.com/o/oauth2/v2/auth?client_id=c1&state=s&code_challenge=x"
private let tick = Duration.milliseconds(20)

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

private func started(_ id: String = "s1") -> ScriptedAuthServer.Reply {
    ok("{\"id\":\"\(id)\",\"url\":\"\(provider)\",\"expires_at\":\"2026-11-22T09:40:00.000Z\"}", status: 201)
}

private func status(_ word: String, id: String? = "s1", reason: String? = nil) -> ScriptedAuthServer.Reply {
    let quoted = { (text: String?) in text.map { "\"\($0)\"" } ?? "null" }
    let ended = ["signed_in", "failed"].contains(word) ? "\"2026-11-22T09:31:12.000Z\"" : "null"
    return ok(
        """
        {"plugin":"rss","status":"\(word)","reason":\(quoted(reason)),"id":\(quoted(id)),
         "started_at":\(id == nil ? "null" : "\"2026-11-22T09:30:00.000Z\""),
         "expires_at":\(id == nil ? "null" : "\"2026-11-22T09:40:00Z\""),"ended_at":\(ended),
         "refused_reason":null,"refused_at":null}
        """)
}

private final class Replies: Sendable {
    private let queue: Mutex<[ScriptedAuthServer.Reply]>

    init(_ replies: [ScriptedAuthServer.Reply]) { queue = Mutex(replies) }
    func next() -> ScriptedAuthServer.Reply { queue.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] } }
    func replace(_ replies: [ScriptedAuthServer.Reply]) { queue.withLock { $0 = replies } }
}

// The scripted server answers the start, then each status read from `reads` in turn, repeating the last.
private final class SignInScript: Sendable {
    private let reads: Replies
    let server: ScriptedAuthServer

    init(start: ScriptedAuthServer.Reply = started(), reads: [ScriptedAuthServer.Reply]) {
        let replies = Replies(reads)
        self.reads = replies
        server = ScriptedAuthServer { request in
            guard request.path == "/plugins/rss/connector/sign-in" else { return .json(404, [:]) }
            return request.method == "POST" ? start : replies.next()
        }
    }

    func then(_ replies: ScriptedAuthServer.Reply...) { reads.replace(replies) }
    var statusReads: Int { server.requests.filter { $0.method == "GET" }.count }
}

// Stands in for `ASWebAuthenticationSession`: it records what it was given and whether it was closed.
@MainActor
private final class FakeSheet: BrowserSession {
    enum Behavior: Sendable {
        case staysOpen
        case returns(URL, after: Duration)
        case personCloses(after: Duration)
    }

    private let behavior: Behavior
    private let completion: @Sendable (URL?, (any Error)?) -> Void
    private let log: SheetLog

    init(_ behavior: Behavior, _ log: SheetLog, completion: @escaping @Sendable (URL?, (any Error)?) -> Void) {
        self.behavior = behavior
        self.log = log
        self.completion = completion
    }

    func start() -> Bool {
        log.note { $0.started += 1 }
        let completion = completion
        switch behavior {
        case .staysOpen: break
        case .returns(let url, let delay):
            Task {
                try? await Task.sleep(for: delay)
                completion(url, nil)
            }
        case .personCloses(let delay):
            Task {
                try? await Task.sleep(for: delay)
                completion(nil, ASWebAuthenticationSessionError(.canceledLogin))
            }
        }
        return true
    }

    func cancel() {
        log.note { $0.canceled += 1 }
        completion(nil, ASWebAuthenticationSessionError(.canceledLogin))
    }
}

private final class SheetLog: Sendable {
    struct Entries {
        var made: [(url: URL, scheme: String, ephemeral: Bool)] = []
        var started = 0
        var canceled = 0
    }

    private let entries = Mutex(Entries())
    func note(_ change: (inout Entries) -> Void) { entries.withLock { change(&$0) } }
    var current: Entries { entries.withLock { $0 } }

    func maker(_ behavior: FakeSheet.Behavior) -> WebSession.Maker {
        { url, scheme, ephemeral, _, completion in
            self.note { $0.made.append((url, scheme, ephemeral)) }
            return FakeSheet(behavior, self, completion: completion)
        }
    }
}

private func appServer(_ scripted: ScriptedAuthServer, _ keychain: Keychain, redirect: String? = redirect) throws
    -> Server
{
    let authorization = try Authorization(
        server: scripted.url, client: .init(name: "Connector tests", scopes: ["connectors.manage"]),
        keychain: keychain, service: service, transport: scripted.transport())
    try authorization.place.keep(
        KeptSignIn(
            clientId: "client-1", grantTypes: ["authorization_code", "refresh_token"], redirect: redirect,
            accessToken: "at-1", refreshToken: "rt-1", scope: "connectors.manage offline_access",
            tokenEndpoint: "\(scripted.origin)/oauth/token", revocationEndpoint: "\(scripted.origin)/oauth/revoke"))
    return try Server(url: scripted.url, credential: #require(try authorization.credential()))
}

// The device's monotonic clock: each read answers the next of `offsets` from when the clock was made, then the last.
// The watch reads it once when the sign-in starts and once before each status read.
private final class Clock: Sendable {
    private let base = ContinuousClock.now
    private let reads = Mutex(0)
    private let offsets: [Duration]

    init(_ offsets: [Duration] = [.zero]) { self.offsets = offsets }

    func now() -> ContinuousClock.Instant {
        reads.withLock {
            $0 += 1
            return base + offsets[min($0, offsets.count) - 1]
        }
    }

    var watch: SignInWatch { SignInWatch(every: tick, now: now) }
}

@MainActor
private func signIn(
    _ server: Server, _ log: SheetLog, _ behavior: FakeSheet.Behavior, ephemeral: Bool = false,
    expecting instanceID: String? = nil, clock: Clock = Clock()
) async throws(MarfaError) -> ConnectorSignInOutcome {
    try await server.signInConnector(
        ofPlugin: "rss", presentingFrom: NSWindow(), prefersEphemeralWebBrowserSession: ephemeral,
        expecting: instanceID, make: log.maker(behavior), watch: clock.watch)
}

private final class Flag: Sendable {
    private let raised = Mutex(false)
    func raise() { raised.withLock { $0 = true } }
    var isRaised: Bool { raised.withLock { $0 } }
}

private func failure(_ call: () async throws -> some Any) async -> MarfaError? {
    do {
        _ = try await call()
        return nil
    } catch {
        return error as? MarfaError
    }
}

// `WebSession` closes a canceled sheet in a main-actor task of its own, after the canceled call has returned.
@MainActor
private func closed(_ log: SheetLog) async -> Bool {
    for _ in 0..<200 where log.current.canceled == 0 {
        try? await Task.sleep(for: .milliseconds(5))
    }
    return log.current.canceled == 1
}

private let callback = URL(string: "\(redirect)?signed_in=rss")!

@Suite(.timeLimit(.minutes(1)))
struct ConnectorSignInTests {
    @Test func theLowLevelCallsSendTheirBodiesAndReadEveryField() async throws {
        let script = SignInScript(
            reads: [
                ok(
                    """
                    {"plugin":"rss","status":"failed","reason":"invalid_client","id":"s1",
                     "started_at":"2026-11-22T09:30:00.000Z","expires_at":"2026-11-22T09:40:00.000Z",
                     "ended_at":"2026-11-22T09:31:12.000Z","refused_reason":"invalid_grant",
                     "refused_at":"2026-11-22T09:45:00.000Z","added":true}
                    """)
            ])
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let server = try appServer(script.server, keychain)
            let start = try await server.startConnectorSignIn(
                ofPlugin: "rss", returningTo: "/done", expecting: instance)
            #expect(start.id == "s1" && start.url.absoluteString == provider)
            #expect(start.expiresAt == Date(timeIntervalSince1970: 1_795_340_400))
            _ = try await server.startConnectorSignIn(ofPlugin: "rss")
            let posts = script.server.requests.filter { $0.method == "POST" }
            #expect(posts.map { String(decoding: $0.body, as: UTF8.self) } == ["{\"return_to\":\"/done\"}", "{}"])
            #expect(posts.map { $0.headers["X-Marfa-Instance-Id"] } == [instance, nil])

            let read = try await server.connectorSignIn(ofPlugin: "rss")
            #expect(script.server.requests.last?.method == "GET" && script.server.requests.last?.body.isEmpty == true)
            #expect(read.plugin == "rss" && read.state == .failed && read.reason == "invalid_client" && read.id == "s1")
            #expect(read.startedAt == Date(timeIntervalSince1970: 1_795_339_800))
            #expect(read.endedAt == Date(timeIntervalSince1970: 1_795_339_872))
            #expect(
                read.refusedReason == "invalid_grant" && read.refusedAt == Date(timeIntervalSince1970: 1_795_340_700))
        }
    }

    @Test func eachStatusWordReadsAndAnUnknownOneIsKept() async throws {
        let words: [(String, ConnectorSignInStatus.State)] = [
            ("none", .notStarted), ("pending", .pending), ("signed_in", .signedIn), ("failed", .failed),
            ("expired", .expired), ("waiting_for_device", .other("waiting_for_device")),
        ]
        for (word, state) in words {
            let script = SignInScript(reads: [status(word, id: word == "none" ? nil : "s1")])
            try await inIsolatedKeychainAsync { keychain, _ async throws in
                let read = try await appServer(script.server, keychain).connectorSignIn(ofPlugin: "rss")
                #expect(read.state == state)
                if word == "none" { #expect(read.id == nil && read.startedAt == nil && read.expiresAt == nil) }
            }
        }
    }

    @Test func theSheetSendsTheRegisteredRedirectAndOpensTheProviderOnItsScheme() async throws {
        let script = SignInScript(reads: [status("pending"), status("signed_in")])
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let server = try appServer(script.server, keychain)
            let log = SheetLog()
            script.then(status("signed_in"))
            let outcome = try await signIn(
                server, log, .returns(callback, after: .milliseconds(30)), ephemeral: true, expecting: instance)
            let post = try #require(script.server.requests.first)
            #expect(post.method == "POST" && post.headers["X-Marfa-Instance-Id"] == instance)
            #expect(String(decoding: post.body, as: UTF8.self) == "{\"return_to\":\"\(redirect)\"}")
            let made = try #require(log.current.made.first)
            #expect(made.url.absoluteString == provider && made.scheme == "so.marfa.tests" && made.ephemeral)
            #expect(outcome.started.id == "s1" && outcome.isSignedIn && !outcome.isReplaced)
            #expect(outcome.status.state == .signedIn)
        }
    }

    @Test func theOutcomeComesFromTheStatusNotFromTheCallback() async throws {
        let script = SignInScript(reads: [status("failed", reason: "invalid_client")])
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let log = SheetLog()
            let outcome = try await signIn(
                try appServer(script.server, keychain), log, .returns(callback, after: .zero))
            #expect(outcome.status.state == .failed && !outcome.isSignedIn)
            #expect(script.statusReads >= 1)
        }
    }

    @Test(arguments: [("failed", "s1", "access_denied"), ("expired", "s1", nil), ("pending", "s2", nil)])
    func aStatusThatEndsThisSignInClosesTheSheet(word: String, id: String, reason: String?) async throws {
        let script = SignInScript(reads: [status("pending"), status("pending"), status(word, id: id, reason: reason)])
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let log = SheetLog()
            let outcome = try await signIn(try appServer(script.server, keychain), log, .staysOpen)
            #expect(log.current.started == 1)
            #expect(await closed(log))
            #expect(outcome.status.id == id && outcome.status.reason == reason)
            #expect(outcome.isReplaced == (id != "s1") && !outcome.isSignedIn)
            #expect(outcome.status.state == (word == "failed" ? .failed : word == "expired" ? .expired : .pending))
            #expect(script.statusReads >= 3)
        }
    }

    @Test func aSignInNoLongerStartedEndsAsReplaced() async throws {
        let script = SignInScript(reads: [status("none", id: nil)])
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let log = SheetLog()
            let outcome = try await signIn(try appServer(script.server, keychain), log, .staysOpen)
            #expect(outcome.isReplaced)
            #expect(await closed(log))
        }
    }

    @Test func closingTheSheetWhileTheSignInIsPendingIsCanceled() async throws {
        let script = SignInScript(reads: [status("pending")])
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let log = SheetLog()
            let error = await failure {
                try await signIn(try appServer(script.server, keychain), log, .personCloses(after: .milliseconds(50)))
            }
            guard case .canceled? = error else {
                Issue.record("expected canceled, got \(String(describing: error))")
                return
            }
            #expect(log.current.canceled == 0)
        }
    }

    @Test func closingTheSheetAfterTheTokenWasStoredIsSignedIn() async throws {
        let script = SignInScript(reads: [status("signed_in")])
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let outcome = try await signIn(
                try appServer(script.server, keychain), SheetLog(), .personCloses(after: .zero))
            #expect(outcome.isSignedIn)
        }
    }

    @Test func aStatusReadThatFailsWhileTheSheetIsOpenIsTriedAgain() async throws {
        let script = SignInScript(
            reads: [
                .failure(.networkConnectionLost), refused(503, "write_contention"), status("failed", reason: "timeout"),
            ])
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let log = SheetLog()
            let outcome = try await signIn(try appServer(script.server, keychain), log, .staysOpen)
            #expect(outcome.status.reason == "timeout")
            #expect(await closed(log))
            #expect(script.statusReads >= 3)
        }
    }

    @Test func theFinalReadsErrorIsThrown() async throws {
        let script = SignInScript(reads: [refused(503, "write_contention")])
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let error = await failure {
                try await signIn(try appServer(script.server, keychain), SheetLog(), .personCloses(after: .zero))
            }
            #expect(
                error?.fixedText.type == "server" && error?.fixedText.code == "write_contention",
                "\(String(describing: error))")
        }
    }

    @Test func cancellingTheTaskClosesTheSheetAndIsCanceled() async throws {
        let script = SignInScript(reads: [status("pending")])
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let server = try appServer(script.server, keychain)
            let log = SheetLog()
            let task = Task { @MainActor in try await signIn(server, log, .staysOpen) }
            while log.current.started == 0 { try await Task.sleep(for: .milliseconds(5)) }
            task.cancel()
            let error = await failure { try await task.value }
            guard case .canceled? = error else {
                Issue.record("expected canceled, got \(String(describing: error))")
                return
            }
            #expect(await closed(log))
        }
    }

    @Test func aSignInPastItsExpiryEndsWithOneMoreRead() async throws {
        let script = SignInScript(reads: [status("pending")])
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let log = SheetLog()
            let outcome = try await signIn(
                try appServer(script.server, keychain), log, .staysOpen,
                clock: Clock([.zero, .zero, .zero, .seconds(700)]))
            #expect(outcome.status.state == .pending && !outcome.isSignedIn && !outcome.isReplaced)
            #expect(await closed(log))
            #expect(script.statusReads == 3)
        }
    }

    // The scripted sign-in lives ten minutes by the server's clock, which a device clock set ahead must not shorten.
    @Test func theExpiryIsTheServersLifetimeAndGraceOnTheDevicesOwnClock() async throws {
        let script = SignInScript(reads: [status("pending")])
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let log = SheetLog()
            let clock = Clock([.zero, .zero, .seconds(629), .seconds(631)])
            let outcome = try await signIn(try appServer(script.server, keychain), log, .staysOpen, clock: clock)
            #expect(outcome.status.state == .pending && !outcome.isSignedIn)
            #expect(await closed(log))
            #expect(script.statusReads == 3)
        }
    }

    @Test func theReadPastExpiryAnswersEvenWithAnErrorThatWouldBeTriedAgain() async throws {
        let script = SignInScript(reads: [status("pending"), refused(503, "write_contention")])
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let log = SheetLog()
            let error = await failure {
                try await signIn(
                    try appServer(script.server, keychain), log, .staysOpen,
                    clock: Clock([.zero, .zero, .seconds(700)]))
            }
            #expect(error?.fixedText.code == "write_contention", "\(String(describing: error))")
            #expect(await closed(log))
            #expect(script.statusReads == 2)
        }
    }

    @Test(arguments: [
        (refused(404, "plugin_not_found"), "plugin_not_found"),
        (refused(403, "forbidden", details: ["required_scope": "connectors.manage"]), "forbidden"),
    ])
    func aStatusReadRefusedAsNotFoundOrForbiddenEndsTheSignIn(reply: ScriptedAuthServer.Reply, code: String)
        async throws
    {
        let script = SignInScript(reads: [status("pending"), reply])
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let log = SheetLog()
            let error = await failure { try await signIn(try appServer(script.server, keychain), log, .staysOpen) }
            #expect(error?.fixedText.code == code, "\(String(describing: error))")
            #expect(await closed(log))
            #expect(script.statusReads == 2)
        }
    }

    // The SwiftUI form's path: the status says the sign-in failed long before the sheet ends, and the sheet is left.
    @Test func withNoWatchTheSheetEndsOnlyByItselfAndTheOutcomeIsReadAfter() async throws {
        let script = SignInScript(reads: [status("failed", reason: "access_denied")])
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let server = try appServer(script.server, keychain)
            let returned = Flag()
            let outcome = try await server.signInConnector(
                ofPlugin: "rss", expecting: nil, timeout: Server.defaultTimeout, watch: nil
            ) { url, scheme in
                #expect(url.absoluteString == provider && scheme == "so.marfa.tests")
                try await Task.sleep(for: .milliseconds(300))
                returned.raise()
                return callback
            }
            #expect(returned.isRaised)
            #expect(outcome.status.state == .failed && outcome.status.reason == "access_denied")
            #expect(script.statusReads == 1)
        }
    }

    @Test(arguments: [("pending", false), ("signed_in", true)])
    func withNoWatchClosingTheSheetDecidesFromTheStatus(word: String, signedIn: Bool) async throws {
        let script = SignInScript(reads: [status(word)])
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let server = try appServer(script.server, keychain)
            var outcome: ConnectorSignInOutcome?
            let error = await failure {
                outcome = try await server.signInConnector(
                    ofPlugin: "rss", expecting: nil, timeout: Server.defaultTimeout, watch: nil
                ) { _, _ in
                    try await Task.sleep(for: .milliseconds(100))
                    throw SignInError.canceled
                }
            }
            if signedIn {
                #expect(outcome?.isSignedIn == true && error == nil)
            } else {
                guard case .canceled? = error else {
                    Issue.record("expected canceled, got \(String(describing: error))")
                    return
                }
            }
            #expect(script.statusReads == 1)
        }
    }

    @Test func aKeyOrASignInWithNoCustomSchemeRedirectIsRefusedBeforeAnyRequest() async throws {
        let script = SignInScript(reads: [status("pending")])
        let log = SheetLog()
        let key = try Server(url: script.server.url, key: "marfa_k1_test")
        let keyError = await failure { try await signIn(key, log, .staysOpen) }
        #expect(keyError?.fixedText.type == "app_sign_in_required", "\(String(describing: keyError))")
        for kept in [nil, "https://app.example/signed-in", "no scheme"] as [String?] {
            try await inIsolatedKeychainAsync { keychain, _ async throws in
                let server = try appServer(script.server, keychain, redirect: kept)
                let error = await failure { try await signIn(server, log, .staysOpen) }
                guard case .invalid? = error else {
                    Issue.record("expected invalid for \(String(describing: kept)), got \(String(describing: error))")
                    return
                }
            }
        }
        #expect(script.server.requests.isEmpty && log.current.made.isEmpty)
    }

    @Test func aRefusedStartOpensNoSheetAndReadsAsItsCase() async throws {
        let cases: [(ScriptedAuthServer.Reply, ConnectorRefusal)] = [
            (
                refused(409, "connector_sign_in_not_declared", details: ["plugin": "rss"]),
                .signInNotDeclared(plugin: "rss")
            ),
            (
                refused(
                    409, "connector_sign_in_settings_missing", details: ["settings": ["client_id", "client_secret"]]),
                .signInSettingsMissing(settings: ["client_id", "client_secret"])
            ),
            (refused(404, "connector_not_found", details: ["plugin": "rss"]), .connectorNotFound),
        ]
        for (reply, refusal) in cases {
            let script = SignInScript(start: reply, reads: [reply])
            try await inIsolatedKeychainAsync { keychain, _ async throws in
                let server = try appServer(script.server, keychain)
                let log = SheetLog()
                let error = await failure { try await signIn(server, log, .staysOpen) }
                #expect(error?.connectorRefusal == refusal, "\(String(describing: error))")
                #expect(log.current.made.isEmpty && script.statusReads == 0)
                let read = await failure { try await server.connectorSignIn(ofPlugin: "rss") }
                #expect(read?.connectorRefusal == refusal)
            }
        }
    }
}
