import Foundation
import Testing

@testable import Marfa

@Suite(
    .serialized,
    .enabled(if: UnclaimedServer.binary != nil, "set MARFA_SERVER_BIN or MARFA_MONOREPO to a built marfa-server"),
    .timeLimit(.minutes(3)))
struct LiveOwnerClaim {
    private let password = "correct horse battery staple"

    private func refusal(_ server: Server, username: String = "first-owner", password: String, code: String) async
        -> OwnerClaimRefusal?
    {
        do {
            _ = try await server.claim(username: username, password: password, code: code)
            return nil
        } catch {
            return error.ownerClaimRefusal
        }
    }

    @Test func aFreshServerIsClaimedOnceAndThenRefusesAsClaimed() async throws {
        let fresh = try await UnclaimedServer.boot()
        defer { fresh.end() }
        let server = try Server(url: fresh.url, key: "no key is sent")

        let wrong = String(fresh.code.reversed())
        #expect(await refusal(server, password: password, code: wrong) == .setupCodeRefused)
        let weak = await refusal(server, password: "x", code: fresh.code)
        guard case .invalidDetails(let fields) = weak else {
            Issue.record("a password of one letter was not refused by field: \(String(describing: weak))")
            return
        }
        #expect(fields.contains { $0.field == .password })

        let owner = try await server.claim(
            username: "First-Owner", password: password, name: "First Owner", code: fresh.code)
        #expect(owner.username == "first-owner" && owner.name == "First Owner" && !owner.id.isEmpty)

        #expect(await refusal(server, username: "second", password: password, code: fresh.code) == .alreadyClaimed)
    }
}
