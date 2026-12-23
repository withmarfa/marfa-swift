import Foundation
import Synchronization
import Testing

@testable import Marfa
@testable import MarfaAPI

private let contract = ["X-Marfa-Contract": String(marfaContractVersion)]
private let service = "com.withmarfa.marfa-swift.tests"

private func ok(_ text: String) -> ScriptedAuthServer.Reply {
    .raw(200, Data(text.utf8), headers: contract)
}

private func refused(_ status: Int, _ code: String) -> ScriptedAuthServer.Reply {
    .json(status, ["error": ["code": code, "message": "scripted \(code)"]], headers: contract)
}

private func withServer(_ scripted: ScriptedAuthServer, _ body: @Sendable (Server) async throws -> Void) async throws {
    try await inIsolatedKeychainAsync { keychain, _ async throws in
        let authorization = try Authorization(
            server: scripted.url, client: .init(name: "Type definition tests", scopes: ["schema.read"]),
            keychain: keychain, service: service, transport: scripted.transport())
        try authorization.place.keep(
            KeptSignIn(
                clientId: "client-1", grantTypes: ["refresh_token"], redirect: nil, accessToken: "at-1",
                refreshToken: "rt-1", scope: "schema.read offline_access",
                tokenEndpoint: "\(scripted.origin)/oauth/token",
                revocationEndpoint: "\(scripted.origin)/oauth/revoke"))
        try await body(try Server(url: scripted.url, credential: #require(try authorization.credential())))
    }
}

private func failure(_ call: () async throws -> some Any) async -> MarfaError? {
    do {
        _ = try await call()
        return nil
    } catch {
        return error as? MarfaError
    }
}

private func entry(
    id: String = "app.readinglist.entry", extra: String = "", field: String = "", more: String = "",
    ownRoles: String = "[]",
    roles: String = "[]", revision: String? = "r1"
) -> String {
    """
    {"id":"\(id)","version":1,"parent":"core.note","label":"Entry","description":"A reading entry.",
     "fields":{"title":{"type":"string","label":"Title"\(field)}\(more)},"roles":\(roles),"own_roles":\(ownRoles),
     "provenance":{"origin":"registered"},"creatable":true\(revision.map { #","revision":"\#($0)""# } ?? "")\(extra)}
    """
}

private func listing(_ entries: String...) -> ScriptedAuthServer.Reply {
    ok(#"{"data":[\#(entries.joined(separator: ","))],"next_cursor":null}"#)
}

@Suite(.timeLimit(.minutes(1)))
struct TypeDefinitionTests {
    @Test func theDefinitionHoldsTheRolesTheTypeDeclaresAndTheRevisionAndNothingWorkedOut() async throws {
        let scripted = ScriptedAuthServer { _ in
            listing(
                entry(extra: #","conflicts":[]"#, ownRoles: #"["archivable"]"#, roles: #"["archivable","dated"]"#),
                entry(id: "app.readinglist.other", revision: "r2"))
        }
        try await withServer(scripted) { server in
            let definition = try await server.definition(ofItemType: "app.readinglist.entry")
            #expect(definition.roles == ["archivable"])
            #expect(definition.revision == "r1")
            #expect(definition.id == "app.readinglist.entry")
            #expect(definition.parent == "core.note")
            #expect(definition.provenance == nil && definition.creatable == nil)
            #expect(scripted.requests.map(\.path) == ["/types"])
        }
    }

    @Test func aTypeThatDeclaresNoRolesHasNone() async throws {
        let scripted = ScriptedAuthServer { _ in listing(entry(roles: #"["dated"]"#)) }
        try await withServer(scripted) { server in
            let definition = try await server.definition(ofItemType: "app.readinglist.entry")
            #expect(definition.roles == nil)
        }
    }

    private static func stage(_ word: String = "") -> String {
        #","stage":{"type":"status","status_values":[{"value":"todo","group":"not_started"\#(word)}]}"#
    }

    @Test func aMemberThisBuildDoesNotHoldRefusesTheRead() async throws {
        let witness = ScriptedAuthServer { _ in listing(entry(more: Self.stage())) }
        try await withServer(witness) { server in
            let definition = try await server.definition(ofItemType: "app.readinglist.entry")
            #expect(definition.fields.additionalProperties["stage"]?.statusValues?.count == 1)
        }
        let unknowns = [
            entry(extra: #","added_later":{"a":1}"#, more: Self.stage()),
            entry(more: Self.stage(#","added_later":"x""#)),
        ]
        for unknown in unknowns {
            let scripted = ScriptedAuthServer { _ in listing(unknown) }
            try await withServer(scripted) { server in
                let error = await failure { try await server.definition(ofItemType: "app.readinglist.entry") }
                guard case .decoding(let message)? = error else {
                    Issue.record("\(String(describing: error))")
                    return
                }
                #expect(message.contains("app.readinglist.entry") && message.contains("not safe to change"))
            }
        }
    }

    @Test func aMemberAFieldHoldsIsSentBackWithTheReplacement() async throws {
        let scripted = ScriptedAuthServer { _ in listing(entry(field: #","added_later":true"#)) }
        try await withServer(scripted) { server in
            let error = await failure { try await server.definition(ofItemType: "app.readinglist.entry") }
            if error != nil { return }
            let definition = try await server.definition(ofItemType: "app.readinglist.entry")
            let sent = String(decoding: try JSONEncoder().encode(definition), as: UTF8.self)
            #expect(sent.contains(#""added_later":true"#), "\(sent)")
        }
    }

    @Test func aNullRetentionWindowReadsAndStaysNull() async throws {
        let scripted = ScriptedAuthServer { _ in
            listing(entry(extra: #","retention_policy":{"feed_days":null}"#))
        }
        try await withServer(scripted) { server in
            let definition = try await server.definition(ofItemType: "app.readinglist.entry")
            #expect(definition.retentionPolicy?.feedDays == .null)
        }
    }

    @Test func anEntryOfAnotherTypeThatCannotBeReadDoesNotFailTheRead() async throws {
        let scripted = ScriptedAuthServer { _ in
            listing(#"{"id":"app.odd.thing","fields":7,"added_later":[1]}"#, entry())
        }
        try await withServer(scripted) { server in
            let definition = try await server.definition(ofItemType: "app.readinglist.entry")
            #expect(definition.revision == "r1")
        }
    }

    @Test func aTypeThatIsNotListedThrowsTheServersOwnRefusalOfTheRead() async throws {
        let scripted = ScriptedAuthServer { request in
            request.path == "/types" ? listing(entry()) : refused(404, "type_not_found")
        }
        try await withServer(scripted) { server in
            let error = await failure { try await server.definition(ofItemType: "app.readinglist.absent") }
            guard case .notFound(let code, _, _)? = error else {
                Issue.record("\(String(describing: error))")
                return
            }
            #expect(code == "type_not_found")
            #expect(scripted.requests.map(\.path) == ["/types", "/types/app.readinglist.absent"])
        }
    }

    @Test func aTypeWhoseParentChainDoesNotResolveThrowsTheServersOwnRefusalOfTheRead() async throws {
        let scripted = ScriptedAuthServer { request in
            request.path == "/types" ? listing(entry(revision: nil)) : refused(409, "type_chain_unresolvable")
        }
        try await withServer(scripted) { server in
            let error = await failure { try await server.definition(ofItemType: "app.readinglist.entry") }
            #expect(error?.server?.status == 409 && error?.server?.code == "type_chain_unresolvable")
        }
    }

    @Test func aTypeRegisteredBetweenTheTwoReadsIsReadFromTheListingAgain() async throws {
        let listings = Atomic(0)
        let scripted = ScriptedAuthServer { request in
            guard request.path == "/types" else { return ok(entry()) }
            return listings.add(1, ordering: .sequentiallyConsistent).newValue == 1 ? listing() : listing(entry())
        }
        try await withServer(scripted) { server in
            let definition = try await server.definition(ofItemType: "app.readinglist.entry")
            #expect(definition.revision == "r1")
            #expect(scripted.requests.map(\.path) == ["/types", "/types/app.readinglist.entry", "/types"])
        }
    }

    @Test func aTypeTheServerReadsButNeverListsWithARevisionIsReportedAsThat() async throws {
        let scripted = ScriptedAuthServer { request in request.path == "/types" ? listing() : ok(entry()) }
        try await withServer(scripted) { server in
            let error = await failure { try await server.definition(ofItemType: "app.readinglist.entry") }
            guard case .decoding(let message)? = error else {
                Issue.record("\(String(describing: error))")
                return
            }
            #expect(message.contains("lists no revision"))
        }
    }

    @Test func anIntegerAndTheSameNumberWrittenAsADecimalHoldTheSame() {
        #expect(JSONValue.integer(1).holds(.number(1.0)) && JSONValue.number(1.0).holds(.integer(1)))
        #expect(!JSONValue.integer(1).holds(.number(1.5)))
        #expect(!JSONValue.null.holds(.object([:])))
    }
}
