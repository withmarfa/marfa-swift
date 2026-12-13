import Foundation
import Testing

@testable import Marfa

@Suite(.timeLimit(.minutes(1)))
struct ACopyDriverSigningOutOfAGrant {
    static let service = "com.withmarfa.marfa-swift.tests"

    static func signedIn(_ server: ScriptedAuthServer, _ keychain: Keychain) throws -> Authorization {
        let authorization = try Authorization(
            server: server.url, client: .init(name: "Driver sign-out tests", scopes: ["core.note:read"]),
            keychain: keychain, service: service, transport: server.transport())
        try authorization.place.keep(
            KeptSignIn(
                clientId: "client-1", grantTypes: ["refresh_token"], redirect: nil, accessToken: "at-1",
                refreshToken: "rt-1", scope: "core.note:read offline_access",
                tokenEndpoint: "\(server.origin)/oauth/token",
                revocationEndpoint: "\(server.origin)/oauth/revoke"))
        return authorization
    }

    static func signOut(
        revoke: ScriptedAuthServer.Reply, passing: Bool = true
    ) async throws -> (result: CopyDriver.SignOutResult, requests: Int) {
        let server = ScriptedAuthServer()
        server.answer { request in
            switch request.path {
            case "/.well-known/oauth-authorization-server": server.discovery()
            case "/oauth/token":
                .json(
                    200,
                    [
                        "access_token": "at-2", "refresh_token": "rt-2", "token_type": "Bearer", "expires_in": 3600,
                        "scope": "core.note:read offline_access",
                    ])
            case "/oauth/revoke": revoke
            default: .json(404, [:])
            }
        }
        let (store, driver) = try await ACopyDriverSigningOut.opened()
        defer { try? FileManager.default.removeItem(at: store) }
        var result: CopyDriver.SignOutResult?
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let authorization = try Self.signedIn(server, keychain)
            result = try await driver.signOut(store: store, using: passing ? authorization : nil) { _ in .removeStore }
        }
        return (try #require(result), server.requests(to: "/oauth/revoke").count)
    }

    @Test func theResultCarriesNotConfirmedWhenTheServerDoesNotAnswerTheRevoke() async throws {
        let (result, revokes) = try await Self.signOut(revoke: .failure(.notConnectedToInternet))
        #expect(result == .signedOut(unsent: 0, discarded: 0, storeRemoved: true, authorization: .notConfirmed))
        #expect(revokes >= 1)
    }

    @Test func theResultCarriesEndedAtServerWhenTheServerEndsTheGrant() async throws {
        let (result, revokes) = try await Self.signOut(revoke: .json(200, [:]))
        #expect(result == .signedOut(unsent: 0, discarded: 0, storeRemoved: true, authorization: .endedAtServer))
        #expect(revokes == 1)
    }

    @Test func theResultSaysNoAuthorizationWasPassedAndRevokesNothing() async throws {
        let (result, revokes) = try await Self.signOut(revoke: .json(200, [:]), passing: false)
        #expect(result == .signedOut(unsent: 0, discarded: 0, storeRemoved: true, authorization: nil))
        #expect(revokes == 0)
    }
}
