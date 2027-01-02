import Foundation
import MarfaTypes
import Synchronization
import Testing

@testable import Marfa

private func root(version: String? = "0.0.160", contract: Int = marfaContractVersion) -> ScriptedAuthServer.Reply {
    var body: [String: any Sendable] = [
        "name": "Marfa", "instance_id": "019a1950-3b30-7000-8000-000000000001", "contract": contract,
        "features": [String](), "max_request_bytes": 1_048_576,
    ]
    if let version { body["version"] = version }
    return .json(200, body, headers: ["X-Marfa-Contract": String(contract)])
}

private func health(claimed: Bool?, status: Int = 200, word: String = "ok") -> ScriptedAuthServer.Reply {
    let claim: any Sendable = claimed.map { $0 as any Sendable } ?? NSNull()
    return .json(status, ["status": word, "claimed": claim, "components": [String: String](), "backups": NSNull()])
}

private func marfa(
    root rootReply: ScriptedAuthServer.Reply = root(), health healthReply: ScriptedAuthServer.Reply,
    issuer: String? = nil
) -> ScriptedAuthServer {
    let scripted = ScriptedAuthServer()
    scripted.answer { request in
        switch request.path {
        case "/": rootReply
        case "/health": healthReply
        case "/.well-known/oauth-authorization-server": scripted.discovery(issuer: issuer)
        default: .json(404, ["error": ["code": "not_found", "message": "no"]])
        }
    }
    return scripted
}

private func check(_ scripted: ScriptedAuthServer, at url: URL? = nil, timeout: Duration = .seconds(5)) async throws
    -> AddressCheck
{
    try await Server(url: url ?? scripted.url, key: "").checkAddress(
        timeout: timeout, session: scripted.transport().session)
}

@Suite(.timeLimit(.minutes(1)))
struct AddressCheckTests {
    @Test func aMarfaWithAnOwnerAtItsOwnAddressIsSignedInTo() async throws {
        let scripted = marfa(health: health(claimed: true))
        #expect(try await check(scripted) == .signIn)
        #expect(scripted.requests.allSatisfy { !$0.headers.keys.contains { $0.lowercased() == "authorization" } })
        #expect(scripted.requests(to: "/").first?.headers["Accept"] == "application/json")
    }

    @Test func aMarfaWithNoOwnerAtItsOwnAddressIsClaimed() async throws {
        #expect(try await check(marfa(health: health(claimed: false))) == .claim)
    }

    @Test(arguments: ["/", "/items/abc?x=1", "#top"])
    func anUntidyAddressIsCheckedAtItsOrigin(tail: String) async throws {
        let scripted = marfa(health: health(claimed: true))
        let host = try #require(scripted.url.host())
        let untidy = try #require(URL(string: "HTTPS://\(host.uppercased())\(tail)"))
        #expect(try await check(scripted, at: untidy) == .signIn)
        #expect(Set(scripted.requests.map(\.path)) == ["/", "/health", "/.well-known/oauth-authorization-server"])
    }

    @Test func anUnclaimedMarfaWithNoAddressRefusesAClaimFromElsewhere() async throws {
        let scripted = marfa(health: health(claimed: false), issuer: "http://localhost:8600")
        #expect(try await check(scripted) == .claimNeedsAddress)
    }

    @Test func anUnclaimedMarfaCheckedAtAnotherLoopbackAddressNamesItsOwn() async throws {
        let scripted = ScriptedAuthServer(host: "127.\(UInt8.random(in: 1...254)).\(UInt8.random(in: 1...254)).9")
        scripted.answer { request in
            switch request.path {
            case "/": root()
            case "/health": health(claimed: false)
            default: scripted.discovery(issuer: "http://localhost:8600")
            }
        }
        #expect(try await check(scripted) == .otherAddress(URL(string: "http://localhost:8600")!, hasOwner: false))
    }

    @Test func aMarfaWithAnOwnerThatSignsInElsewhereNamesTheAddress() async throws {
        let scripted = marfa(health: health(claimed: true), issuer: "https://mira.marfa.so")
        #expect(try await check(scripted) == .otherAddress(URL(string: "https://mira.marfa.so")!, hasOwner: true))
    }

    @Test func aMarfaWithNoOwnerAndAnotherAddressNamesIt() async throws {
        let scripted = marfa(health: health(claimed: false), issuer: "https://mira.marfa.so")
        #expect(try await check(scripted) == .otherAddress(URL(string: "https://mira.marfa.so")!, hasOwner: false))
    }

    @Test func aMarfaWithAnOwnerAndNoAddressNamesItsLoopbackAddress() async throws {
        let scripted = marfa(health: health(claimed: true), issuer: "http://localhost:8600")
        #expect(try await check(scripted) == .otherAddress(URL(string: "http://localhost:8600")!, hasOwner: true))
    }

    @Test(arguments: ["0.0.159", "0.0.99"])
    func anOlderMarfaIsTooOldAndOnlyItsRootIsRead(version: String) async throws {
        let scripted = marfa(root: root(version: version), health: health(claimed: true))
        #expect(try await check(scripted) == .tooOld(served: version, oldest: Server.oldestRelease))
        #expect(scripted.requests.map(\.path) == ["/"])
    }

    @Test(arguments: ["0.0.160", "0.1.0", "1.0.0", "0.0.0", "build-test", "0.0.12a"])
    func aReleaseTheCoreDoesNotCallOldIsNotTooOld(version: String) async throws {
        #expect(try await check(marfa(root: root(version: version), health: health(claimed: true))) == .signIn)
    }

    @Test func aMarfaOfAnotherContractIsNeverAnErrorAndItsHealthIsNotRead() async throws {
        let newer = marfa(root: root(contract: marfaContractVersion + 1), health: health(claimed: true))
        #expect(try await check(newer) == .tooNew(served: UInt64(marfaContractVersion + 1)))
        #expect(newer.requests.map(\.path) == ["/"])
    }

    @Test func aMarfaThatCannotReadItsDatabaseCannotSayWhetherItHasAnOwner() async throws {
        let scripted = marfa(health: health(claimed: nil, status: 503, word: "down"))
        #expect(try await check(scripted) == .ownerUnknown)
    }

    @Test func aDegradedMarfaStillAnswersItsOwner() async throws {
        #expect(try await check(marfa(health: health(claimed: false, status: 503, word: "down"))) == .claim)
    }

    @Test(arguments: [
        ScriptedAuthServer.Reply.json(404, ["error": "no"]),
        .raw(200, Data("<html>a blog</html>".utf8), headers: ["Content-Type": "text/html"]),
        .json(200, ["name": "something else"]),
        .json(200, ["instance_id": ""]),
        .raw(301, Data(), headers: ["Location": "https://elsewhere.example/"]),
    ])
    func anAnswerThatIsNotAMarfasRootIsNotAMarfa(reply: ScriptedAuthServer.Reply) async throws {
        let scripted = marfa(root: reply, health: health(claimed: true))
        guard case .notMarfa(let reason) = try await check(scripted) else {
            Issue.record("not refused as not a Marfa")
            return
        }
        #expect(reason.hasPrefix(scripted.origin))
        #expect(scripted.requests.map(\.path) == ["/"])
    }

    @Test func aMarfaRootWithNoHealthOrSignInIsNotAMarfa() async throws {
        let scripted = ScriptedAuthServer { request in
            request.path == "/" ? root() : .json(404, ["error": ["code": "not_found", "message": "no"]])
        }
        guard case .notMarfa = try await check(scripted) else {
            Issue.record("not refused as not a Marfa")
            return
        }
    }

    @Test(arguments: [
        (URLError.Code.cannotFindHost, AddressCheck.Unreachable.Reason.notFound),
        (.dnsLookupFailed, .notFound),
        (.cannotConnectToHost, .refused),
        (.timedOut, .timedOut),
        (.notConnectedToInternet, .offline),
        (.serverCertificateUntrusted, .untrustedCertificate),
        (.networkConnectionLost, .other),
    ])
    func noAnswerIsUnreachableWithAReasonAPersonCanRead(code: URLError.Code, reason: AddressCheck.Unreachable.Reason)
        async throws
    {
        let scripted = ScriptedAuthServer { _ in .failure(code) }
        guard case .unreachable(let unreachable) = try await check(scripted) else {
            Issue.record("not unreachable")
            return
        }
        #expect(unreachable.reason == reason && unreachable.error.code == code)
        #expect(!unreachable.description.isEmpty)
    }

    // The time limits a check that times out gave its reads. The first `answered` reads wait for their answer and the rest
    // run out at once, so the speed of the machine decides nothing.
    static func limits(_ scripted: ScriptedAuthServer, answered: Int) async throws -> [Duration] {
        let limits = Mutex<[Duration]>([])
        let answer = try await Server(url: scripted.url, key: "").checkAddress(
            timeout: .milliseconds(200), session: scripted.transport().session
        ) { limit in
            let asked = limits.withLock { limits in
                limits.append(limit)
                return limits.count
            }
            if asked <= answered { try await Task.sleep(for: .seconds(3600)) }
        }
        #expect(answer == .unreachable(.init(URLError(.timedOut))))
        return limits.withLock { $0 }
    }

    @Test func aServerThatNeverAnswersIsUnreachableWithinTheTimeLimit() async throws {
        let limits = try await Self.limits(ScriptedAuthServer { _ in .silence }, answered: 0)
        #expect(limits == [.milliseconds(200)])
    }

    @Test func aHealthThatNeverAnswersEndsTheCheckWithinTwoTimeLimits() async throws {
        let scripted = ScriptedAuthServer { request in request.path == "/" ? root() : .silence }
        let limits = try await Self.limits(scripted, answered: 1)
        #expect(limits == [.milliseconds(200), .milliseconds(200), .milliseconds(200)])
    }

    @Test func aCanceledCheckIsUnreachableAsCanceled() async throws {
        let scripted = ScriptedAuthServer { _ in .silence }
        let session = scripted.transport().session
        let server = try Server(url: scripted.url, key: "")
        let task = Task { await server.checkAddress(timeout: .seconds(30), session: session) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        guard case .unreachable(let unreachable) = await task.value else {
            Issue.record("not unreachable")
            return
        }
        #expect(unreachable.reason == .canceled)
    }

    @Test func theOldestReleaseIsTheOneTheCoreRefusesBelow() async throws {
        let local = try await LocalServer.start(contract: marfaContractVersion) { _, path in
            path == "/"
                ? (
                    200, "application/json",
                    #"{"name":"t","version":"0.0.1","instance_id":"test-instance","contract":\#(marfaContractVersion),"features":[]}"#
                )
                : (404, "application/json", #"{"error":{"code":"not_found","message":"no"}}"#)
        }
        defer { local.stop() }
        let copy = try await WorkingCopy.open(store: temporaryStore(), server: try Server(url: local.url, key: "key"))
        await #expect {
            _ = try await copy.hydrate(types: ["core.note"], tier: .feed)
        } throws: { error in
            guard case .serverTooOld(_, let oldest, _)? = error as? MarfaError else { return false }
            return oldest == Server.oldestRelease
        }
        await copy.close()
    }

    @Test func anAddressThatIsNotHTTPIsNotAMarfa() async throws {
        let server = try Server(url: try #require(URL(string: "ftp://files.example")), key: "")
        guard case .notMarfa = await server.checkAddress() else {
            Issue.record("not refused")
            return
        }
    }
}
