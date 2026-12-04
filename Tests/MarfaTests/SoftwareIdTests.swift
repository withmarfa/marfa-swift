import Foundation
import Testing

@testable import Marfa

private let service = "com.withmarfa.marfa-swift.tests"

@Suite(.timeLimit(.minutes(1)))
struct SoftwareIdTests {
    private func client(softwareId: String? = nil) -> Authorization.Client {
        Authorization.Client(
            name: "Software id tests", redirect: URL(string: "so.marfa.tests:/signed-in"), scopes: ["core.note:read"],
            softwareId: softwareId)
    }

    private func server() -> ScriptedAuthServer {
        let server = ScriptedAuthServer()
        let discovery = server.discovery(issParameter: nil)
        server.answer { request in
            switch request.path {
            case "/.well-known/oauth-authorization-server": discovery
            case "/oauth/register": .json(201, ["client_id": "client-1"])
            case "/oauth/token":
                .json(
                    200,
                    [
                        "access_token": "at", "refresh_token": "rt", "token_type": "Bearer", "expires_in": 3600,
                        "scope": "core.note:read offline_access",
                    ])
            case "/oauth/device-authorization": .json(400, ["error": "access_denied"])
            default: .json(404, [:])
            }
        }
        return server
    }

    private func registrations(of server: ScriptedAuthServer) -> [[String: Any]] {
        server.requests(to: "/oauth/register").map(\.json)
    }

    private func browserSignIn(
        _ server: ScriptedAuthServer, client: Authorization.Client, bundleIdentifier: String?
    ) async throws {
        var transport = server.transport()
        transport.bundleIdentifier = bundleIdentifier
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let authorization = try Authorization(
                server: server.url, client: client, keychain: keychain, service: service, transport: transport)
            _ = try await authorization.signIn { url, _ in
                let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first { $0.name == "state" }?.value
                return URL(string: "so.marfa.tests:/signed-in?code=c&state=\(state ?? "")")!
            }
        }
    }

    @Test func aBrowserSignInRegistersTheBundleIdentifier() async throws {
        let server = server()
        try await browserSignIn(server, client: client(), bundleIdentifier: "com.example.app")
        #expect(registrations(of: server).map { $0["software_id"] as? String } == ["com.example.app"])
    }

    @Test func aDeviceSignInRegistersTheBundleIdentifier() async throws {
        let server = server()
        var transport = server.transport()
        transport.bundleIdentifier = "com.example.app"
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let authorization = try Authorization(
                server: server.url, client: client(), keychain: keychain, service: service, transport: transport)
            _ = try? await authorization.startDeviceSignIn()
        }
        #expect(registrations(of: server).map { $0["software_id"] as? String } == ["com.example.app"])
    }

    @Test func theAppsOwnValueTakesThePlaceOfTheBundleIdentifier() async throws {
        let server = server()
        try await browserSignIn(
            server, client: client(softwareId: "com.example.own"), bundleIdentifier: "com.example.app")
        #expect(registrations(of: server).map { $0["software_id"] as? String } == ["com.example.own"])
    }

    @Test func twoSignInsOfTheSameAppSendTheSameValue() async throws {
        let server = server()
        try await browserSignIn(server, client: client(), bundleIdentifier: "com.example.app")
        try await browserSignIn(server, client: client(), bundleIdentifier: "com.example.app")
        let sent = registrations(of: server).map { $0["software_id"] as? String }
        #expect(sent == ["com.example.app", "com.example.app"])
    }

    @Test(arguments: [nil, ""])
    func aProcessWithNoBundleIdentifierAndNoValueOfItsOwnRegistersWithoutOne(bundleIdentifier: String?) async throws {
        let server = server()
        try await browserSignIn(server, client: client(), bundleIdentifier: bundleIdentifier)
        let sent = registrations(of: server)
        #expect(sent.count == 1)
        #expect(sent.first?["software_id"] == nil)
    }

    @Test func aHundredCharactersAreSentAndMoreAreRefusedBeforeAnyRequest() async throws {
        let server = server()
        let limit = String(repeating: "a", count: 100)
        try await browserSignIn(server, client: client(softwareId: limit), bundleIdentifier: nil)
        #expect(registrations(of: server).first?["software_id"] as? String == limit)

        let refused = self.server()
        let tooLong: [(Authorization.Client, String?)] = [
            (client(softwareId: limit + "a"), nil), (client(), limit + "a"),
        ]
        for (client, bundle) in tooLong {
            await #expect(throws: SignInError.invalidSoftwareId) {
                try await browserSignIn(refused, client: client, bundleIdentifier: bundle)
            }
        }
        var transport = refused.transport()
        transport.bundleIdentifier = nil
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let authorization = try Authorization(
                server: refused.url, client: client(softwareId: limit + "a"), keychain: keychain, service: service,
                transport: transport)
            await #expect(throws: SignInError.invalidSoftwareId) { try await authorization.startDeviceSignIn() }
        }
        #expect(refused.requests(to: "/oauth/register").isEmpty)
        #expect(refused.requests(to: "/.well-known/oauth-authorization-server").isEmpty)
    }

    @Test func theLimitCountsUnicodeScalarsAsMarfaDoes() async throws {
        let limit = String(repeating: "😀", count: 100)
        #expect(limit.utf16.count == 200)
        let server = server()
        try await browserSignIn(server, client: client(softwareId: limit), bundleIdentifier: nil)
        #expect(registrations(of: server).first?["software_id"] as? String == limit)

        let refused = self.server()
        await #expect(throws: SignInError.invalidSoftwareId) {
            try await browserSignIn(refused, client: client(softwareId: limit + "😀"), bundleIdentifier: nil)
        }
        #expect(refused.requests(to: "/oauth/register").isEmpty)
        #expect(refused.requests(to: "/.well-known/oauth-authorization-server").isEmpty)
    }
}
