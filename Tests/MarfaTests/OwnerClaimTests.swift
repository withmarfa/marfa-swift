import Foundation
import MarfaTypes
import Testing

@testable import Marfa

private let service = "com.withmarfa.marfa-swift.tests"
private let contract = ["X-Marfa-Contract": String(marfaContractVersion), "Content-Type": "application/json"]
private let password = "correct horse battery staple"
private let code = "75Q6R-LAWUF-V4P3I-F4D7C-ZM7KG"

private func answer(_ status: Int, _ body: String, _ extra: [String: String] = [:]) -> ScriptedAuthServer.Reply {
    .raw(status, Data(body.utf8), headers: contract.merging(extra) { $1 })
}

private func refusal(_ status: Int, _ code: String, details: String? = nil) -> ScriptedAuthServer.Reply {
    let tail = details.map { #","details":\#($0)"# } ?? ""
    return answer(status, #"{"error":{"code":"\#(code)","message":"refused"\#(tail)}}"#)
}

private let created = answer(
    201,
    #"{"id":"01a248c3-b5d3-72ff-b601-d3765b6ae247","username":"alex","email":null,"name":"Alex","avatar":null,"created_at":"2026-12-06T00:31:55.347Z"}"#
)

private func signedIn(_ scripted: ScriptedAuthServer, _ keychain: Keychain) throws -> Server {
    let authorization = try Authorization(
        server: scripted.url, client: .init(name: "Claim tests", scopes: ["core.note:read"]), keychain: keychain,
        service: service, transport: scripted.transport())
    try authorization.place.keep(
        KeptSignIn(
            clientId: "client-1", grantTypes: ["refresh_token"], redirect: nil, accessToken: "at-1",
            refreshToken: "rt-1", scope: "core.note:read offline_access",
            tokenEndpoint: "\(scripted.origin)/oauth/token", revocationEndpoint: "\(scripted.origin)/oauth/revoke"))
    return try Server(url: scripted.url, credential: #require(try authorization.credential()))
}

private func claimError(_ server: Server, code: String = code, password: String = password) async -> MarfaError? {
    do {
        _ = try await server.claim(username: "alex", password: password, code: code)
        return nil
    } catch {
        return error
    }
}

@Suite(.timeLimit(.minutes(1)))
struct OwnerClaimTests {
    @Test func aClaimSendsTheDetailsWithNoCredentialAndNoOriginAndAnswersTheOwner() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in created }
            let server = try signedIn(scripted, keychain)
            let owner = try await server.claim(
                username: "Alex", password: password, name: "Alex", email: "a@example.com", code: code)
            #expect(owner.id == "01a248c3-b5d3-72ff-b601-d3765b6ae247")
            #expect(owner.username == "alex" && owner.name == "Alex" && owner.email == nil)
            #expect(abs(owner.createdAt.timeIntervalSince1970 - 1_796_517_115.347) < 0.001)

            let request = try #require(scripted.requests(to: "/owner").first)
            #expect(request.method == "POST" && scripted.requests.count == 1)
            #expect(request.json["username"] as? String == "Alex")
            #expect(request.json["password"] as? String == password)
            #expect(request.json["name"] as? String == "Alex")
            #expect(request.json["email"] as? String == "a@example.com")
            #expect(request.json["code"] as? String == code)
            #expect(Set(request.json.keys) == ["username", "password", "name", "email", "code"])
            let names = Set(request.headers.keys.map { $0.lowercased() })
            #expect(!names.contains("authorization") && !names.contains("origin") && !names.contains("cookie"))
            #expect(request.headers["X-Marfa-Contract"] == String(marfaContractVersion))
        }
    }

    @Test func aClaimWithNoNameOrEmailSendsNeither() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in created }
            _ = try await signedIn(scripted, keychain).claim(username: "alex", password: password, code: code)
            let sent = try #require(scripted.requests(to: "/owner").first).json
            #expect(Set(sent.keys) == ["username", "password", "code"])
        }
    }

    @Test func aClaimFromAServerMadeFromAKeySendsNoKey() async throws {
        let scripted = ScriptedAuthServer { _ in created }
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let signed = try signedIn(scripted, keychain)
            #expect(signed.key != "")
            _ = try await signed.claim(username: "alex", password: password, code: code)
        }
        #expect(scripted.requests.allSatisfy { $0.headers["Authorization"] == nil })
    }

    @Test func aRefusedSetupCodeIsTypedAndDoesNotRenewTheSignIn() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in refusal(401, "setup_proof_invalid") }
            let error = await claimError(try signedIn(scripted, keychain))
            #expect(error?.ownerClaimRefusal == .setupCodeRefused, "\(String(describing: error))")
            #expect(scripted.requests.map(\.path) == ["/owner"], "a refused code tried to renew the sign-in")
        }
    }

    @Test func aClaimedInstanceIsTyped() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in refusal(409, "owner_exists") }
            let error = await claimError(try signedIn(scripted, keychain))
            #expect(error?.ownerClaimRefusal == .alreadyClaimed, "\(String(describing: error))")
        }
    }

    @Test func aClaimFromOffTheMachineWithNoSignInAddressIsTyped() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in refusal(403, "forbidden") }
            let error = await claimError(try signedIn(scripted, keychain))
            #expect(error?.ownerClaimRefusal == .needsSignInAddress, "\(String(describing: error))")
            #expect(scripted.requests.map(\.path) == ["/owner"], "a refused claim tried to renew the sign-in")
        }
    }

    @Test func eachRefusedFieldIsNamedWithItsMessage() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let details =
                #"{"errors":[{"path":"/username","message":"Use letters."},{"path":"/email","message":"Bad."},{"path":"/color","message":"Odd."}]}"#
            let scripted = ScriptedAuthServer { _ in refusal(400, "validation_error", details: details) }
            let error = await claimError(try signedIn(scripted, keychain))
            #expect(
                error?.ownerClaimRefusal
                    == .invalidDetails([
                        .init(field: .username, message: "Use letters."), .init(field: .email, message: "Bad."),
                        .init(field: .other("/color"), message: "Odd."),
                    ]))
        }
    }

    @Test func aPasswordTheServerRefusesIsTypedWithoutRepeatingIt() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let details = #"{"errors":[{"path":"/password","message":"Password must be at least 8 characters."}]}"#
            let scripted = ScriptedAuthServer { _ in refusal(400, "validation_error", details: details) }
            let error = await claimError(try signedIn(scripted, keychain), password: "short")
            #expect(
                error?.ownerClaimRefusal
                    == .invalidDetails([.init(field: .password, message: "Password must be at least 8 characters.")]))
            #expect(!"\(String(describing: error))".contains("short"))
        }
    }

    @Test func anUndeclaredKeyIsAValidationErrorNotAFieldRefusal() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in
                refusal(400, "validation_error", details: #"{"unknown_body_fields":["nope"]}"#)
            }
            let error = await claimError(try signedIn(scripted, keychain))
            #expect(error?.ownerClaimRefusal == nil)
            guard case .validation? = error else {
                Issue.record("expected validation, got \(String(describing: error))")
                return
            }
        }
    }

    @Test(arguments: [
        ("7", UInt64?.some(7)), ("Sun, 06 Nov 1994 08:49:57 GMT", UInt64?.some(20)), ("soon", UInt64?.none),
    ])
    func aRateLimitCarriesTheWait(header: String, seconds: UInt64?) async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in
                answer(
                    429, #"{"error":{"code":"rate_limited","message":"slow down"}}"#,
                    ["Retry-After": header, "Date": "Sun, 06 Nov 1994 08:49:37 GMT"])
            }
            let error = await claimError(try signedIn(scripted, keychain))
            #expect(
                error?.ownerClaimRefusal == .rateLimited(retryAfterSeconds: seconds), "\(String(describing: error))")
        }
    }

    @Test func aSlowServerEndsAtTheTimeout() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in .silence }
            let server = try signedIn(scripted, keychain)
            do {
                _ = try await server.claim(
                    username: "alex", password: password, code: code, timeout: .milliseconds(300))
                Issue.record("a silent server answered")
            } catch let error as MarfaError {
                guard case .network = error else { throw error }
            }
        }
    }

    @Test func anAnswerThatIsNotAnOwnerIsADecodingError() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            for body in ["{}", #"{"id":"x","username":"a","email":null,"name":"A","created_at":"yesterday"}"#] {
                let scripted = ScriptedAuthServer { _ in answer(201, body) }
                let error = await claimError(try signedIn(scripted, keychain))
                guard case .decoding? = error else {
                    Issue.record("expected decoding for \(body), got \(String(describing: error))")
                    continue
                }
            }
        }
    }

    @Test func anotherErrorIsNotAClaimRefusal() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in .failure(.notConnectedToInternet) }
            #expect(await claimError(try signedIn(scripted, keychain))?.ownerClaimRefusal == nil)
        }
    }
}
