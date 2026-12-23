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

private let stored = """
    {"id":"app.readinglist.entry","label":"Entry","plural":"Entries","version":1,"fields":{},"revision":"r2",
     "creatable":true,"provenance":{"origin":"registered"}}
    """

private let id = "app.readinglist.entry"

@Suite(.timeLimit(.minutes(1)))
struct TypeDefinitionTests {
    @Test func theDefinitionHoldsTheRolesTheTypeDeclaresAndTheRevisionAndNothingWorkedOut() async throws {
        let scripted = ScriptedAuthServer { _ in
            listing(
                entry(
                    extra: #","conflicts":[{"declared":18446744073709551615}],"ancestor_guidance":[]"#,
                    ownRoles: #"["archivable"]"#, roles: #"["archivable","dated"]"#),
                entry(id: "app.readinglist.other", revision: "r2"))
        }
        try await withServer(scripted) { server in
            let definition = try await server.definition(ofItemType: id)
            #expect(
                try definition.json()
                    == #"{"id":"app.readinglist.entry","version":1,"parent":"core.note","label":"Entry","#
                    + #""description":"A reading entry.","fields":{"title":{"type":"string","label":"Title"}},"#
                    + #""roles":["archivable"],"revision":"r1"}"#)
            #expect(scripted.requests.map(\.path) == ["/types"])
        }
    }

    @Test func aTypeThatDeclaresNoRolesHasNone() async throws {
        let scripted = ScriptedAuthServer { _ in listing(entry(roles: #"["dated"]"#)) }
        try await withServer(scripted) { server in
            let definition = try await server.definition(ofItemType: id)
            #expect(definition["roles"] == nil)
        }
    }

    @Test func membersThisBuildDoesNotKnowOrderAndTextAreSentBackAsTheyWereListed() async throws {
        let guidance = String(repeating: "Ünïcode 📚 \\\"e\u{301}\\\" \\\\ \\n 𝄞 ", count: 20_000)
        let scripted = ScriptedAuthServer { request in
            let known = entry(
                extra: #","added_later":{"z":[1,null],"a":123456789012345680000}"#,
                field: #","added_later":true"#,
                more: #","guide":{"type":"string","description":"\#(guidance)"},"area":{"type":"string"}"#)
            return request.method == "PUT" ? ok(stored) : listing(known)
        }
        try await withServer(scripted) { server in
            var definition = try await server.definition(ofItemType: id)
            var fields = try #require(definition["fields"]?.object)
            var area = try #require(fields["area"]?.object)
            area["label"] = "Area"
            fields["area"] = .object(area)
            definition["fields"] = .object(fields)

            _ = try await server.replace(itemType: id, with: definition)

            let sent = try #require(scripted.requests.last)
            #expect(sent.method == "PUT" && sent.path == "/types/\(id)")
            let expected =
                #"{"id":"app.readinglist.entry","version":1,"parent":"core.note","label":"Entry","#
                + #""description":"A reading entry.","fields":{"title":{"type":"string","label":"Title","#
                + #""added_later":true},"guide":{"type":"string","description":"\#(guidance)"},"#
                + #""area":{"type":"string","label":"Area"}},"#
                + #""revision":"r1","added_later":{"z":[1,null],"a":1.2345678901234568e+20}}"#
            #expect(sent.body == Data(expected.utf8))
        }
    }

    @Test func aNumberThatWouldBeWrittenBackRoundedRefusesTheReadOfThatTypeAlone() async throws {
        let large = #","pages":{"type":"integer","maximum":18446744073709551615}"#
        let scripted = ScriptedAuthServer { _ in
            listing(entry(more: large), entry(id: "app.readinglist.other", revision: "r2"))
        }
        try await withServer(scripted) { server in
            let error = await failure { try await server.definition(ofItemType: id) }
            guard case .decoding(let message)? = error else {
                Issue.record("\(String(describing: error))")
                return
            }
            #expect(message.contains(id) && message.hasSuffix("at fields.pages.maximum"))
            let other = try await server.definition(ofItemType: "app.readinglist.other")
            #expect(other["revision"] == "r2")
        }
    }

    @Test func aReplaceSendsForceAndTheExpectedInstanceOnlyWhenAsked() async throws {
        let instance = Live.uuidV7()
        let scripted = ScriptedAuthServer { _ in ok(stored) }
        try await withServer(scripted) { server in
            _ = try await server.replace(itemType: id, with: ["fields": [:]])
            let answer = try await server.replace(
                itemType: id, with: ["fields": [:]], force: true, expecting: instance)
            #expect(answer.value2.revision == "r2")
            let sent = scripted.requests
            #expect(sent.map { $0.query ?? "" } == ["", "force=true"])
            #expect(sent.map { $0.headers["X-Marfa-Instance-Id"] } == [nil, instance])
        }
    }

    @Test func aStaleReplaceIsAVersionConflictThatNamesTheCurrentRevision() async throws {
        let scripted = ScriptedAuthServer { _ in
            .json(
                409,
                [
                    "error": [
                        "code": "version_conflict", "message": "changed since you read it",
                        "details": ["revision": "r9"] as [String: String],
                    ] as [String: any Sendable]
                ], headers: contract)
        }
        try await withServer(scripted) { server in
            let error = await failure {
                try await server.replace(itemType: id, with: ["fields": [:], "revision": "r1"])
            }
            guard case .versionConflict? = error else {
                Issue.record("\(String(describing: error))")
                return
            }
            #expect(error?.currentRevision == "r9" && error?.currentVersion == nil)
        }
    }

    @Test func anEntryOfAnotherTypeThatCannotBeReadDoesNotFailTheRead() async throws {
        let scripted = ScriptedAuthServer { _ in
            listing(#"{"id":"app.odd.thing","fields":7,"added_later":[1]}"#, entry())
        }
        try await withServer(scripted) { server in
            let definition = try await server.definition(ofItemType: id)
            #expect(definition["revision"] == "r1")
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
            let error = await failure { try await server.definition(ofItemType: id) }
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
            let definition = try await server.definition(ofItemType: id)
            #expect(definition["revision"] == "r1")
            #expect(scripted.requests.map(\.path) == ["/types", "/types/\(id)", "/types"])
        }
    }

    @Test func aTypeTheServerReadsButNeverListsWithARevisionIsReportedAsThat() async throws {
        let scripted = ScriptedAuthServer { request in request.path == "/types" ? listing() : ok(entry()) }
        try await withServer(scripted) { server in
            let error = await failure { try await server.definition(ofItemType: id) }
            guard case .decoding(let message)? = error else {
                Issue.record("\(String(describing: error))")
                return
            }
            #expect(message.contains("lists no revision"))
        }
    }
}
