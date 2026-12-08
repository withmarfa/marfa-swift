import Foundation
import Synchronization
import Testing

@testable import Marfa

private let service = "com.withmarfa.marfa-swift.tests"
private let client = Authorization.Client(
    name: "Setup link tests", redirect: URL(string: "so.marfa.tests:/signed-in"), scopes: ["core.note:read"])

private func unclaimed(_ server: ScriptedAuthServer) {
    let discovery = server.discovery()
    server.answer { request in
        switch request.path {
        case "/.well-known/oauth-authorization-server": discovery
        case "/oauth/register": .json(201, ["client_id": "client-1"])
        case "/oauth/token":
            .json(
                200,
                [
                    "access_token": "at-1", "refresh_token": "rt-1", "token_type": "Bearer", "expires_in": 3600,
                    "scope": "core.note:read offline_access",
                ])
        default: .json(404, [:])
        }
    }
}

private final class Opened: Sendable {
    private let seen = Mutex<URL?>(nil)
    var url: URL? { seen.withLock { $0 } }
    func open(_ url: URL) { seen.withLock { $0 = url } }
}

private func approving(_ opened: Opened) -> @MainActor @Sendable (URL, String) async throws -> URL {
    { url, _ in
        opened.open(url)
        let returnTo = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "return_to" }?.value
        let authorize = URLComponents(string: returnTo ?? "")
        let state = authorize?.queryItems?.first { $0.name == "state" }?.value
        return URL(string: "so.marfa.tests:/signed-in?code=the-code&state=\(state ?? "")")!
    }
}

@Suite(.timeLimit(.minutes(1)))
struct SetupLinkSignInTests {
    @Test func opensTheLinkWithTheAuthorizationRequestAsItsReturnToKeepingTheFragmentThenSignsIn() async throws {
        let server = ScriptedAuthServer()
        unclaimed(server)
        let ticket = String(repeating: "a1", count: 32)
        let link = try #require(URL(string: "\(server.origin)/setup#handoff=\(ticket)"))
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let authorization = try Authorization(
                server: server.url, client: client, keychain: keychain, service: service,
                transport: server.transport())
            let opened = Opened()
            let credential = try await authorization.signIn(setupLink: link, browser: approving(opened))

            let url = try #require(opened.url)
            #expect(url.absoluteString.hasPrefix("\(server.origin)/setup?return_to=%2Foauth%2Fauthorize%3F"))
            #expect(url.absoluteString.hasSuffix("#handoff=\(ticket)"))
            let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            #expect(parts.path == "/setup" && parts.fragment == "handoff=\(ticket)")
            #expect(parts.queryItems?.count == 1)
            let returnTo = try #require(parts.queryItems?.first { $0.name == "return_to" }?.value)
            let authorize = try #require(URLComponents(string: returnTo))
            #expect(authorize.scheme == nil && authorize.host == nil && authorize.path == "/oauth/authorize")
            func value(_ name: String) -> String? { authorize.queryItems?.first { $0.name == name }?.value }
            #expect(value("client_id") == "client-1" && value("response_type") == "code")
            #expect(value("redirect_uri") == "so.marfa.tests:/signed-in")
            #expect(value("scope") == "core.note:read offline_access")
            #expect(value("code_challenge_method") == "S256" && (value("state") ?? "").count >= 43)

            #expect(try #require(server.requests(to: "/oauth/token").first).form["code"] == "the-code")
            #expect(credential.scopes == ["core.note:read", "offline_access"])
            #expect(try authorization.place.read()?.accessToken == "at-1")
        }
    }

    @Test func aPlusInTheRequestSurvivesTheReturnTo() throws {
        let authorize = try #require(URL(string: "https://m.example/oauth/authorize?scope=a%2Bb&state=x+y"))
        let link = try #require(URL(string: "https://m.example/setup#handoff=t"))
        let opened = try Authorization.setupAddress(link, returningTo: authorize)
        let returnTo = URLComponents(url: opened, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
        #expect(returnTo == "/oauth/authorize?scope=a%2Bb&state=x+y")
    }

    @Test func aLinkWithAQueryKeepsItAndReplacesAReturnTo() throws {
        let authorize = try #require(URL(string: "https://m.example/oauth/authorize?state=s"))
        let link = try #require(URL(string: "https://m.example/setup?lang=en&return_to=%2Felsewhere#handoff=t"))
        let opened = try Authorization.setupAddress(link, returningTo: authorize)
        #expect(
            opened.absoluteString
                == "https://m.example/setup?lang=en&return_to=%2Foauth%2Fauthorize%3Fstate%3Ds#handoff=t")
    }

    @Test(arguments: [
        "https://elsewhere.example/setup#handoff=t", "http://SERVER/setup#handoff=t",
        "https://SERVER:8443/setup#handoff=t",
    ])
    func aLinkOffTheServersSignInAddressIsRefusedBeforeAnyBrowserOpens(link: String) async throws {
        let server = ScriptedAuthServer()
        unclaimed(server)
        let host = try #require(server.url.host())
        let refusedLink = try #require(URL(string: link.replacingOccurrences(of: "SERVER", with: host)))
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let authorization = try Authorization(
                server: server.url, client: client, keychain: keychain, service: service,
                transport: server.transport())
            let opened = Opened()
            await #expect(throws: SignInError.otherServer) {
                _ = try await authorization.signIn(setupLink: refusedLink, browser: approving(opened))
            }
            #expect(opened.url == nil)
            #expect(server.requests(to: "/oauth/register").isEmpty)
            #expect(try authorization.place.read() == nil)
        }
    }

    @Test func aLinkAtTheServerInCapitalsIsTheServers() async throws {
        let server = ScriptedAuthServer()
        unclaimed(server)
        let host = try #require(server.url.host())
        let link = try #require(URL(string: "HTTPS://\(host.uppercased()):443/setup#handoff=t"))
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let authorization = try Authorization(
                server: server.url, client: client, keychain: keychain, service: service,
                transport: server.transport())
            let opened = Opened()
            _ = try await authorization.signIn(setupLink: link, browser: approving(opened))
            #expect(opened.url?.absoluteString.hasSuffix("#handoff=t") == true)
        }
    }

    @Test func anApprovalForAnotherStateIsRefusedAsForAnyBrowserSignIn() async throws {
        let server = ScriptedAuthServer()
        unclaimed(server)
        let link = try #require(URL(string: "\(server.origin)/setup#handoff=t"))
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let authorization = try Authorization(
                server: server.url, client: client, keychain: keychain, service: service,
                transport: server.transport())
            await #expect(throws: SignInError.stateMismatch) {
                _ = try await authorization.signIn(setupLink: link) { _, _ in
                    URL(string: "so.marfa.tests:/signed-in?code=the-code&state=another")!
                }
            }
            #expect(server.requests(to: "/oauth/token").isEmpty)
        }
    }
}
