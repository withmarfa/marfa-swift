import Foundation
import Testing

@testable import Marfa
@testable import MarfaAPI

let ownerContract = ["X-Marfa-Contract": String(marfaContractVersion)]
let ownerService = "com.withmarfa.marfa-swift.tests"
let ownerInstance = "01a1011b-b5e5-7be6-8f3b-77492475b5a4"

func ownerOK(_ text: String, status: Int = 200, headers: [String: String] = [:]) -> ScriptedAuthServer.Reply {
    .raw(status, Data(text.utf8), headers: ownerContract.merging(headers) { $1 })
}

func ownerRefused(
    _ status: Int, _ code: String, message: String? = nil, details: [String: any Sendable]? = nil,
    headers: [String: String] = [:]
) -> ScriptedAuthServer.Reply {
    var error: [String: any Sendable] = ["code": code, "message": message ?? "scripted \(code)"]
    if let details { error["details"] = details }
    return .json(status, ["error": error], headers: ownerContract.merging(headers) { $1 })
}

func withOwnerServer(_ scripted: ScriptedAuthServer, _ body: @Sendable (Server) async throws -> Void) async throws {
    try await inIsolatedKeychainAsync { keychain, _ async throws in
        let authorization = try Authorization(
            server: scripted.url, client: .init(name: "Owner tests", scopes: ["sign_ins:manage"]),
            keychain: keychain, service: ownerService, transport: scripted.transport())
        try authorization.place.keep(
            KeptSignIn(
                clientId: "client-1", grantTypes: ["refresh_token"], redirect: nil, accessToken: "at-1",
                refreshToken: "rt-1", scope: "sign_ins:manage offline_access",
                tokenEndpoint: "\(scripted.origin)/oauth/token",
                revocationEndpoint: "\(scripted.origin)/oauth/revoke"))
        try await body(try Server(url: scripted.url, credential: #require(try authorization.credential())))
    }
}

func ownerFailure(_ call: () async throws -> some Any) async -> MarfaError? {
    do {
        _ = try await call()
        return nil
    } catch {
        return error as? MarfaError
    }
}
