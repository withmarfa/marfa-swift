import Foundation
import Testing

@testable import Marfa

private let client = Authorization.Client(
    name: "Memory keychain tests", redirect: URL(string: "so.marfa.tests:/signed-in"), scopes: ["core.note:read"])

private func signingIn(_ server: ScriptedAuthServer) {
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
        case "/oauth/revoke": .json(200, [:])
        default: .json(404, [:])
        }
    }
}

private let approve: @MainActor @Sendable (URL, String) async throws -> URL = { url, _ in
    let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value
    return URL(string: "so.marfa.tests:/signed-in?code=the-code&state=\(state ?? "")")!
}

@Suite(.timeLimit(.minutes(1)))
struct MemoryKeychainSignInTests {
    @Test func twoAuthorizationsOnTheMemoryKeychainAndOneServiceShareTheSignIn() async throws {
        let server = ScriptedAuthServer()
        signingIn(server)
        let service = "com.withmarfa.marfa-swift.tests.memory.\(UUID().uuidString)"
        func authorization(_ service: String) throws -> Authorization {
            try Authorization(
                server: server.url, client: client, keychain: .memory, service: service, transport: server.transport())
        }
        let first = try authorization(service)
        #expect(try first.credential() == nil)
        _ = try await first.signIn(browser: approve)

        let second = try authorization(service)
        let shared = try #require(try second.credential())
        #expect(try shared.accessToken() == "at-1")
        #expect(try authorization("\(service).other").credential() == nil)

        #expect(try await second.signOut() == .endedAtServer)
        #expect(try first.credential() == nil)
    }

    @Test func theMemoryKeychainIsOneKeychain() {
        #expect(Keychain.memory == Keychain.memory)
        #expect(Keychain.memory != Keychain.system)
    }
}
