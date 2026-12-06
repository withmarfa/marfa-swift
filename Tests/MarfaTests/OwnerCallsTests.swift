import Foundation
import Synchronization
import Testing

@testable import Marfa
@testable import MarfaAPI

private let contract = ["X-Marfa-Contract": String(marfaContractVersion)]
private let instance = "01a1011b-b5e5-7be6-8f3b-77492475b5a4"
private let service = "com.withmarfa.marfa-swift.tests"

private func ok(_ text: String, status: Int = 200, headers: [String: String] = [:]) -> ScriptedAuthServer.Reply {
    .raw(status, Data(text.utf8), headers: contract.merging(headers) { $1 })
}

private func refused(
    _ status: Int, _ code: String, message: String? = nil, details: [String: any Sendable]? = nil,
    headers: [String: String] = [:]
) -> ScriptedAuthServer.Reply {
    var error: [String: any Sendable] = ["code": code, "message": message ?? "scripted \(code)"]
    if let details { error["details"] = details }
    return .json(status, ["error": error], headers: contract.merging(headers) { $1 })
}

private func withServer(_ scripted: ScriptedAuthServer, _ body: @Sendable (Server) async throws -> Void) async throws {
    try await inIsolatedKeychainAsync { keychain, _ async throws in
        let authorization = try Authorization(
            server: scripted.url, client: .init(name: "Owner tests", scopes: ["sign_ins:manage"]),
            keychain: keychain, service: service, transport: scripted.transport())
        try authorization.place.keep(
            KeptSignIn(
                clientId: "client-1", grantTypes: ["refresh_token"], redirect: nil, accessToken: "at-1",
                refreshToken: "rt-1", scope: "sign_ins:manage offline_access",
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

private func sent(_ request: ScriptedAuthServer.Request?) -> String {
    String(decoding: request?.body ?? Data(), as: UTF8.self)
}

private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0])

private let signInJSON = """
    {"id":"s1","kind":"app","name":"Reader","created_at":"2026-11-21T10:00:00.000Z","last_used_at":null,
     "expires_at":"2026-12-21T10:00:00Z","client_ip":"203.0.113.9","user_agent":null,"minted_by":null}
    """

@Suite(.timeLimit(.minutes(1)))
struct OwnerProfileCallsTests {
    @Test func aProfileReadsOnlyWhatTheKeyCouldRead() async throws {
        let scripted = ScriptedAuthServer { _ in ok("{\"name\":\"August\",\"email\":null}") }
        try await withServer(scripted) { server in
            let profile = try await server.ownerProfile()
            #expect(profile.name == "August" && profile.username == nil && profile.email == nil && profile.avatar == nil)
            scripted.answer { _ in
                ok("{\"name\":\"A\",\"username\":\"a\",\"email\":\"a@x.test\",\"avatar\":\"https://x.test/profile/avatar\"}")
            }
            let full = try await server.ownerProfile()
            #expect(full.email == "a@x.test" && full.avatar == URL(string: "https://x.test/profile/avatar"))
            #expect(scripted.requests.map(\.path) == ["/profile", "/profile"])
        }
    }

    @Test func anUpdateSendsOnlyWhatChangedAndClearsAnEmailWithNull() async throws {
        let scripted = ScriptedAuthServer { _ in ok("{\"name\":\"B\"}") }
        try await withServer(scripted) { server in
            _ = try await server.updateOwnerProfile(name: "B", email: .clear, removingAvatar: true, expecting: instance)
            let first = scripted.requests[0]
            #expect(first.method == "PATCH" && first.headers["X-Marfa-Instance-Id"] == instance)
            #expect(first.json as NSDictionary == ["name": "B", "email": NSNull(), "avatar": NSNull()])
            _ = try await server.updateOwnerProfile(username: "b", email: .set("b@x.test"))
            #expect(scripted.requests[1].json as NSDictionary == ["username": "b", "email": "b@x.test"])
            let empty = await failure { try await server.updateOwnerProfile() }
            if case .invalid? = empty {} else { Issue.record("an update with nothing to change was sent") }
            #expect(scripted.requests.count == 2)
        }
    }

    @Test func anAvatarOfTheWrongTypeOrOverTwoMebibytesIsRefusedBeforeItIsSent() async throws {
        let scripted = ScriptedAuthServer { _ in ok("{}") }
        try await withServer(scripted) { server in
            for bad in [Data("GIF89a".utf8), Data(), png + Data(count: 2 * 1_048_576)] {
                let refusal = await failure { try await server.replaceOwnerAvatar(bad) }
                if case .invalid? = refusal {} else { Issue.record("an avatar the server would refuse was sent") }
            }
            #expect(scripted.requests.isEmpty)
            let exact = png + Data(count: 2 * 1_048_576 - png.count)
            _ = try await server.replaceOwnerAvatar(exact, expecting: instance)
            #expect(scripted.requests.first?.method == "PUT" && scripted.requests.first?.path == "/profile/avatar")
            #expect(scripted.requests.first?.body == exact)
        }
    }

    @Test func anAvatarIsReadWithItsFormatAndAnUnreadableOneIsRefused() async throws {
        let scripted = ScriptedAuthServer { _ in .raw(200, png, headers: contract.merging(["Content-Type": "image/png"]) { $1 }) }
        try await withServer(scripted) { server in
            let avatar = try await server.ownerAvatar()
            #expect(avatar.data == png && avatar.format == .png)
            scripted.answer { _ in .raw(200, Data("<html>".utf8), headers: contract) }
            let refusal = await failure { try await server.ownerAvatar() }
            if case .decoding? = refusal {} else { Issue.record("a body that is not an image was read as an avatar") }
        }
    }

    @Test func aRefusalToWriteTheProfileIsTheKeyMissingPermission() async throws {
        let scripted = ScriptedAuthServer { _ in
            refused(403, "forbidden", details: ["required_scope": "profile:write"])
        }
        try await withServer(scripted) { server in
            let refusal = await failure { try await server.updateOwnerProfile(name: "x") }
            guard case .forbidden(_, _, let answer)? = refusal else { Issue.record("not forbidden"); return }
            #expect(answer?.details?.object?["required_scope"]?.string == "profile:write")
        }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct OwnerSignInCallsTests {
    @Test func signInsReadWithDatesKindsAndAnUnknownKindKept() async throws {
        let scripted = ScriptedAuthServer { _ in
            ok(
                "{\"data\":[\(signInJSON),"
                    + signInJSON.replacingOccurrences(of: "\"kind\":\"app\"", with: "\"kind\":\"watch\"")
                    .replacingOccurrences(of: "\"s1\"", with: "\"s2\"") + "],\"next_cursor\":null}")
        }
        try await withServer(scripted) { server in
            let list = try await server.signIns()
            #expect(list.map(\.kind) == [.app, .other("watch")] && list.map(\.id) == ["s1", "s2"])
            #expect(list[0].createdAt == Date(timeIntervalSince1970: 1_795_255_200) && list[0].lastUsedAt == nil)
            #expect(list[0].expiresAt == Date(timeIntervalSince1970: 1_797_847_200))
            #expect(list[0].clientIP == "203.0.113.9" && list[0].userAgent == nil)
            scripted.answer { _ in ok("{\"data\":[],\"next_cursor\":null}") }
            #expect(try await server.signIns().isEmpty)
        }
    }

    @Test func renamingAndEndingSendTheirQueryAndAnEndingNamesWhatStillUsesAVendor() async throws {
        let scripted = ScriptedAuthServer { request in
            request.method == "PATCH"
                ? ok(signInJSON)
                : ok(
                    "{\"ok\":true,\"data\":[{\"vendor\":\"reader\",\"still_used_by\":"
                        + "[{\"client_id\":\"c2\",\"name\":\"Other\",\"signed_in\":true,\"keys\":2}]}]}")
        }
        try await withServer(scripted) { server in
            let renamed = try await server.rename(signIn: "s1", to: "Reader", expecting: instance)
            #expect(renamed.id == "s1" && sent(scripted.requests[0]) == "{\"name\":\"Reader\"}")
            let ending = try await server.end(signIn: "s1", revokingKeys: true, data: .remove(.ownerConfirmed))
            #expect(scripted.requests[1].path == "/owner/sign-ins/s1")
            #expect(scripted.requests[1].query?.contains("revoke_keys=true") == true)
            #expect(scripted.requests[1].query?.contains("remove_data=true") == true)
            #expect(ending.vendorsStillInUse.first?.vendor == "reader")
            #expect(ending.vendorsStillInUse.first?.users == [.init(clientID: "c2", name: "Other", isSignedIn: true, keys: 2)])
            _ = try await server.end(signIn: "s1")
            #expect(scripted.requests[2].query == nil)
        }
    }

    @Test func endingAllOfAKindEndsEachAndReportsWhichFailed() async throws {
        let scripted = ScriptedAuthServer { request in
            switch (request.method, request.path) {
            case ("GET", _):
                ok(
                    "{\"data\":["
                        + ["a", "b", "c"].map {
                            signInJSON.replacingOccurrences(of: "\"s1\"", with: "\"\($0)\"")
                        }.joined(separator: ",")
                        + ",\(signInJSON.replacingOccurrences(of: "\"s1\"", with: "\"k\"").replacingOccurrences(of: "\"app\"", with: "\"key\""))"
                        + "],\"next_cursor\":null}")
            case (_, "/owner/sign-ins/b"): refused(404, "sign_in_not_found")
            default: ok("{\"ok\":true}")
            }
        }
        try await withServer(scripted) { server in
            let result = try await server.endSignIns(ofKind: .app, keeping: ["c"])
            #expect(result.ended == ["a"])
            #expect(result.failed.map(\.id) == ["b"] && result.failed.first?.error.ownerRefusal == .signInNotFound)
            #expect(scripted.requests.filter { $0.method == "DELETE" }.map(\.path) == ["/owner/sign-ins/a", "/owner/sign-ins/b"])
        }
    }

    @Test func aMissingSignInAndAConfirmationNeededAreTyped() async throws {
        let scripted = ScriptedAuthServer { _ in refused(404, "sign_in_not_found") }
        try await withServer(scripted) { server in
            #expect(await failure { try await server.end(signIn: "x") }?.ownerRefusal == .signInNotFound)
            #expect(await failure { try await server.end(signIn: "") }?.ownerRefusal == nil)
            scripted.answer { _ in
                .json(
                    401, ["error": ["code": "insufficient_user_authentication", "message": "sign in again"]],
                    headers: contract.merging(["WWW-Authenticate": #"Bearer error="insufficient_user_authentication", max_age="300""#]) { $1 })
            }
            let refusal = await failure { try await server.deleteOwnerPasskey(id: "p1") }
            guard case .confirmationRequired(let maxAge, _, _)? = refusal else {
                Issue.record("not a confirmation: \(String(describing: refusal))"); return
            }
            #expect(maxAge == 300)
        }
    }

    @Test func aRateLimitCarriesItsRetryAfter() async throws {
        let scripted = ScriptedAuthServer { _ in refused(429, "rate_limited", headers: ["Retry-After": "30"]) }
        try await withServer(scripted) { server in
            let refusal = await failure { try await server.signIns() }
            guard case .rateLimited(_, _, let seconds, _)? = refusal else { Issue.record("not limited"); return }
            #expect(seconds == 30)
        }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct OwnerPasskeyCallsTests {
    @Test func passkeysReadRenameDeleteAndGiveTheirAddLink() async throws {
        let passkey = "{\"id\":\"p1\",\"name\":null,\"created_at\":\"2026-11-21T10:00:00Z\",\"last_used_at\":null}"
        let scripted = ScriptedAuthServer { request in
            switch (request.method, request.path) {
            case ("GET", "/owner/passkeys"): ok("{\"data\":[\(passkey)],\"next_cursor\":null}")
            case ("GET", _): ok("{\"url\":\"https://x.test/passkeys/add\"}")
            case ("PATCH", _): ok(passkey.replacingOccurrences(of: "null,\"created", with: "\"Mac\",\"created"))
            default: ok("{\"ok\":true}")
            }
        }
        try await withServer(scripted) { server in
            let listed = try await server.ownerPasskeys()
            #expect(listed.map(\.id) == ["p1"] && listed[0].name == nil && listed[0].lastUsedAt == nil)
            #expect(try await server.rename(passkey: "p1", to: "Mac", expecting: instance).name == "Mac")
            try await server.deleteOwnerPasskey(id: "p1", expecting: instance)
            #expect(try await server.passkeyAddURL() == URL(string: "https://x.test/passkeys/add"))
            #expect(
                scripted.requests.map { "\($0.method) \($0.path)" } == [
                    "GET /owner/passkeys", "PATCH /owner/passkeys/p1", "DELETE /owner/passkeys/p1",
                    "GET /owner/passkeys/add-url",
                ])
            #expect(scripted.requests[2].headers["X-Marfa-Instance-Id"] == instance)
        }
    }

    @Test func aMissingPasskeyIsTyped() async throws {
        let scripted = ScriptedAuthServer { _ in refused(404, "passkey_not_found") }
        try await withServer(scripted) { server in
            #expect(await failure { try await server.rename(passkey: "x", to: "y") }?.ownerRefusal == .passkeyNotFound)
        }
    }
}

private let keyJSON = """
    {"id":"k1","label":"Backup","source":"backup","sources":["backup","sync"],
     "permissions":["items.purge","keys.mint","connectors.host","time.travel"],"oauth_client_id":"c1",
     "default_tier":"library","type_permissions":{"core.note":"write","core.secret":"none","core.future":"admin"},
     "extension_permissions":{"core.note":"read"},"edge_permissions":{"*":"read"},"metadata_permissions":{},
     "profile_permissions":{"name":"read"},
     "enforcement_override":{"strict_mode":{"types":["core.note"]}},
     "created_at":"2026-11-21T10:00:00.000Z","expires_at":"2026-12-21T10:00:00Z","last_used_at":null}
    """

@Suite(.timeLimit(.minutes(1)))
struct APIKeyCallsTests {
    @Test func aKeyReadsWithTypedPermissionsAndKeepsWhatABuildDoesNotKnow() async throws {
        let scripted = ScriptedAuthServer { _ in ok(keyJSON) }
        try await withServer(scripted) { server in
            let key = try await server.currentKey()
            #expect(scripted.requests.first?.path == "/keys/current")
            #expect(key.permissions == [.itemsPurge, .keysMint, .connectorsHost, .other("time.travel")])
            #expect(key.typePermissions == ["core.note": .write, "core.secret": .none, "core.future": .other("admin")])
            #expect(key.defaultTier == .library && key.sources == ["backup", "sync"] && key.oauthClientID == "c1")
            #expect(key.createdAt == Date(timeIntervalSince1970: 1_795_255_200) && key.lastUsedAt == nil)
            #expect(key.expiresAt == Date(timeIntervalSince1970: 1_797_847_200))
            #expect(key.enforcementOverride?.object?["strict_mode"] != nil && key.metadataPermissions.isEmpty)
            scripted.answer { _ in ok(keyJSON.replacingOccurrences(of: "\"library\"", with: "\"archive\"")) }
            #expect(try await server.currentKey().defaultTier == .other("archive"))
        }
    }

    @Test func listingAnEmptyPageGivesNoKeys() async throws {
        let scripted = ScriptedAuthServer { _ in ok("{\"data\":[],\"next_cursor\":null}") }
        try await withServer(scripted) { server in
            let none = try await server.apiKeys()
            #expect(none.isEmpty)
            scripted.answer { _ in ok("{\"data\":[\(keyJSON)],\"next_cursor\":null}") }
            let one = try await server.apiKeys()
            #expect(one.map(\.id) == ["k1"])
        }
    }

    @Test func aCreatedKeyShowsItsSecretOnceAndNeverWhenPrinted() async throws {
        let created = keyJSON.replacingOccurrences(of: "{\"id\":\"k1\",", with: "{\"id\":\"k1\",\"key\":\"mk_s3cr3t-value\",")
        let scripted = ScriptedAuthServer { _ in ok(created, status: 201) }
        try await withServer(scripted) { server in
            let made = try await server.createKey(
                NewAPIKey(
                    label: "Backup", source: "backup", sources: ["backup"], permissions: [.itemsPurge],
                    defaultTier: .feed, typePermissions: ["core.note": .write], profilePermissions: ["name": .read],
                    expiresAt: Date(timeIntervalSince1970: 1_797_847_200), ownerKey: true),
                expecting: instance)
            #expect(made.secret == "mk_s3cr3t-value" && made.key.id == "k1")
            let sentBody = try #require(scripted.requests.first).json
            #expect(sentBody["label"] as? String == "Backup" && sentBody["owner_key"] as? Bool == true)
            #expect(sentBody["permissions"] as? [String] == ["items.purge"] && sentBody["default_tier"] as? String == "feed")
            #expect(sentBody["type_permissions"] as? [String: String] == ["core.note": "write"])
            #expect(sentBody["expires_at"] as? String == "2026-12-21T10:00:00Z")
            #expect(sentBody["edge_permissions"] == nil && sentBody["enforcement_override"] == nil)
            var dumped = ""
            dump(made, to: &dumped)
            for text in [String(describing: made), String(reflecting: made), "\(made)", dumped] {
                #expect(!text.contains("s3cr3t") && !text.contains("mk_"))
            }
            #expect(String(describing: made).contains("k1"))
        }
    }

    @Test func aKeyWithAnEmptyLabelOrSourceIsRefusedBeforeItIsSent() async throws {
        let scripted = ScriptedAuthServer { _ in ok(keyJSON, status: 201) }
        try await withServer(scripted) { server in
            for new in [NewAPIKey(label: "", source: "s"), NewAPIKey(label: "l", source: "")] {
                let refusal = await failure { try await server.createKey(new) }
                if case .invalid? = refusal {} else { Issue.record("a key the server would refuse was sent") }
            }
            #expect(scripted.requests.isEmpty)
        }
    }

    @Test func aSourceAnotherKeyHoldsIsTypedAndAGrantConflictIsNot() async throws {
        let scripted = ScriptedAuthServer { _ in refused(409, "conflict", details: ["source": "backup"]) }
        try await withServer(scripted) { server in
            #expect(await failure { try await server.createKey(NewAPIKey(label: "l", source: "backup")) }?.ownerRefusal
                == .keySourceTaken(source: "backup"))
            scripted.answer { _ in refused(409, "conflict") }
            #expect(await failure { try await server.createKey(NewAPIKey(label: "l", source: "backup")) }?.ownerRefusal
                == .grantChanged)
        }
    }

    @Test func anUpdateSendsOnlyWhatChangesAndRevokingSendsADelete() async throws {
        let scripted = ScriptedAuthServer { request in request.method == "DELETE" ? ok("{\"ok\":true}") : ok(keyJSON) }
        try await withServer(scripted) { server in
            _ = try await server.update(
                key: "k1",
                APIKeyChanges(
                    label: "New", enforcementOverride: .clear, expiresAt: .clear, narrowOnly: true),
                expecting: instance)
            #expect(scripted.requests[0].method == "PATCH" && scripted.requests[0].path == "/keys/k1")
            #expect(
                scripted.requests[0].json as NSDictionary == [
                    "label": "New", "expires_at": NSNull(), "enforcement_override": NSNull(), "narrow_only": true,
                ])
            try await server.revoke(key: "k1", expecting: instance)
            #expect(scripted.requests[1].method == "DELETE" && scripted.requests[1].path == "/keys/k1")
            let empty = await failure { try await server.update(key: "k1", APIKeyChanges()) }
            if case .invalid? = empty {} else { Issue.record("an update of nothing was sent") }
        }
    }

    @Test func aMissingKeyAndAMissingPermissionAreTyped() async throws {
        let scripted = ScriptedAuthServer { _ in refused(404, "key_not_found") }
        try await withServer(scripted) { server in
            #expect(await failure { try await server.revoke(key: "x") }?.ownerRefusal == .keyNotFound)
            scripted.answer { _ in refused(403, "forbidden", details: ["required_scope": "keys.mint"]) }
            guard case .forbidden(_, _, let answer)? = await failure({ try await server.apiKeys() }) else {
                Issue.record("not forbidden")
                return
            }
            #expect(answer?.details?.object?["required_scope"]?.string == "keys.mint")
        }
    }
}

private let appVendor = "app.acme"
private let appDataPath = "/app-vendors/\(appVendor)/data"

private func removal(removed: Int, types: Int, remaining: Int) -> ScriptedAuthServer.Reply {
    .json(
        200,
        ["vendor": appVendor, "removed_items": removed, "removed_types": types, "remaining_items": remaining],
        headers: contract)
}

private func pages(_ scripted: ScriptedAuthServer, _ replies: [ScriptedAuthServer.Reply]) {
    let count = Mutex(0)
    scripted.answer { _ in
        let index = count.withLock { value in
            defer { value += 1 }
            return value
        }
        return replies[min(index, replies.count - 1)]
    }
}

private let grantJSON = """
    {"id":"grt_1","kind":"app","client_id":"client-1","client_name":"Acme","origins":["https://acme.test"],
     "scopes":["content:read"],"vendors":["app.acme"],"status":"active",
     "granted_at":"2026-11-01T00:00:00Z","last_used_at":null}
    """

@Suite(.timeLimit(.minutes(1)))
struct AppCallsTests {
    @Test func aRemovalRepeatsUntilNothingIsLeftAndAddsUpWhatEachCallRemoved() async throws {
        let scripted = ScriptedAuthServer()
        pages(
            scripted,
            [
                removal(removed: 1000, types: 0, remaining: 1500), removal(removed: 1000, types: 0, remaining: 500),
                removal(removed: 500, types: 3, remaining: 0),
            ])
        try await withServer(scripted) { server in
            let result = try await server.removeAppData(vendor: appVendor, .ownerConfirmed, expecting: instance)
            #expect(result.isComplete && result.removedItems == 2500 && result.removedTypes == 3)
            let sent = scripted.requests(to: appDataPath)
            #expect(sent.count == 3)
            #expect(sent.allSatisfy { $0.method == "DELETE" && $0.headers["X-Marfa-Instance-Id"] == instance })
        }
    }

    @Test func aFailureAfterAPageIsReturnedWithWhatTheServerAnsweredAndIsNotComplete() async throws {
        let scripted = ScriptedAuthServer()
        pages(scripted, [removal(removed: 1000, types: 0, remaining: 200), refused(409, "type_in_use")])
        try await withServer(scripted) { server in
            let result = try await server.removeAppData(vendor: appVendor, .ownerConfirmed)
            #expect(!result.isComplete && result.removedItems == 1000 && result.remainingItems == 200)
            #expect(result.stoppedBy?.ownerRefusal == .typeInUse)
            #expect(scripted.requests(to: appDataPath).count == 2)
        }
    }

    @Test func aRefusalOfTheFirstCallIsThrownAndAFirstCallOverTheCapIsTyped() async throws {
        let scripted = ScriptedAuthServer()
        pages(scripted, [refused(403, "forbidden")])
        try await withServer(scripted) { server in
            let error = await failure { try await server.removeAppData(vendor: appVendor, .ownerConfirmed) }
            #expect(error?.code() == "forbidden")
            #expect(scripted.requests(to: appDataPath).count == 1)
            scripted.answer { _ in refused(400, "bulk_cap_exceeded", details: ["cap": 1000]) }
            let capped = await failure { try await server.disconnect(grant: "grt_1", data: .remove(.ownerConfirmed)) }
            #expect(capped?.ownerRefusal == .bulkCapExceeded(cap: 1000), "\(String(describing: capped))")
        }
    }

    @Test func aServerThatRemovesNothingWhileItemsAreLeftStopsTheLoop() async throws {
        let scripted = ScriptedAuthServer()
        pages(scripted, [removal(removed: 0, types: 0, remaining: 7)])
        try await withServer(scripted) { server in
            let result = try await server.removeAppData(vendor: appVendor, .ownerConfirmed)
            #expect(!result.isComplete && result.remainingItems == 7 && result.stoppedBy != nil)
            #expect(scripted.requests(to: appDataPath).count == 1)
            pages(scripted, [removal(removed: 0, types: 0, remaining: 0)])
            let gone = try await server.removeAppData(vendor: appVendor, .ownerConfirmed)
            #expect(gone.isComplete && gone.removedItems == 0)
        }
    }

    @Test func theDataListSendsThePageAndReadsEveryStateAndAnUnknownStateIsKept() async throws {
        let page = """
            {"vendor":"app.acme","client_id":"client-1",
             "types":[{"type":"app.acme.note","active":1,"archived":0,"trashed":1}],
             "data":[{"id":"itm_1","type":"app.acme.note","version":1,"name":"One","source":"acme",
                      "state":"trashed","created_at":"2026-11-01T00:00:00.5Z",
                      "web_url":"https://marfa.example/i/itm_1","app_url":"marfa://instance-1/itm_1"},
                     {"id":"itm_2","type":"app.acme.note","version":3,"name":"Two","source":"acme",
                      "state":"frozen","created_at":"2026-11-01T00:00:00Z",
                      "web_url":"https://marfa.example/i/itm_2","app_url":"marfa://instance-1/itm_2"}],
             "next_cursor":"c2"}
            """
        let scripted = ScriptedAuthServer { _ in ok(page) }
        try await withServer(scripted) { server in
            let answer = try await server.appData(vendor: appVendor, after: "c1", limit: 10)
            #expect(answer.types == [.init(type: "app.acme.note", active: 1, archived: 0, trashed: 1)])
            #expect(answer.items.map(\.state) == [.trashed, .other("frozen")] && answer.next == "c2")
            #expect(answer.items[0].createdAt == Date(timeIntervalSince1970: 1_793_491_200.5))
            #expect(answer.items[0].webURL == URL(string: "https://marfa.example/i/itm_1"))
            #expect(answer.clientID == "client-1")
            let sentQuery = Set((scripted.requests[0].query ?? "").split(separator: "&").map(String.init))
            #expect(sentQuery == ["limit=10", "cursor=c1"])
            scripted.answer { _ in
                ok("{\"vendor\":\"app.acme\",\"client_id\":null,\"types\":[],\"data\":[],\"next_cursor\":null}")
            }
            let empty = try await server.appData(vendor: appVendor)
            #expect(empty.items.isEmpty && empty.types.isEmpty && empty.next == nil && empty.clientID == nil)
            let tooMany = await failure { try await server.appData(vendor: appVendor, limit: 201) }
            if case .invalid? = tooMany {} else { Issue.record("a page over the limit was sent") }
        }
    }

    @Test(arguments: [false, true])
    func aDisconnectKeepsTheDataUnlessTheOwnerConfirmedRemovingIt(removing: Bool) async throws {
        let scripted = ScriptedAuthServer { _ in ok("{\"ok\":true}") }
        try await withServer(scripted) { server in
            let data: AppDataOnDisconnect = removing ? .remove(.ownerConfirmed) : .keep
            try await server.disconnect(grant: "grt_1", data: data)
            try await server.end(signIn: "sgn_1", data: data)
            let sent = scripted.requests(to: "/grants/grt_1") + scripted.requests(to: "/owner/sign-ins/sgn_1")
            #expect(sent.count == 2)
            for request in sent {
                #expect(request.method == "DELETE")
                #expect((request.query ?? "").contains("remove_data=true") == removing)
                #expect(!(request.query ?? "").contains("revoke_keys"))
            }
        }
    }

    @Test func aDisconnectByDefaultSendsNeitherChoice() async throws {
        let scripted = ScriptedAuthServer { _ in ok("{\"ok\":true}") }
        try await withServer(scripted) { server in
            try await server.disconnect(grant: "grt_1")
            try await server.end(signIn: "sgn_1", revokingKeys: true)
            #expect(scripted.requests(to: "/grants/grt_1").first?.query ?? "" == "")
            #expect(scripted.requests(to: "/owner/sign-ins/sgn_1").first?.query == "revoke_keys=true")
        }
    }

    @Test func grantsAndVendorsReadTheirVendorsKindsAndClientName() async throws {
        let vendors = """
            {"data":[{"vendor":"app.acme","client_id":"client-1","software_id":null,"client_name":"Acme",
                      "claimed_at":"2026-11-01T00:00:00.822Z"},
                     {"vendor":"app.free","client_id":null,"software_id":null,"client_name":null,
                      "claimed_at":"2026-11-01T00:00:00Z"}],"next_cursor":null}
            """
        let scripted = ScriptedAuthServer { request in
            request.path == "/grants"
                ? ok("{\"data\":[\(grantJSON),\(grantJSON.replacingOccurrences(of: "\"app\",", with: "\"kiosk\","))],\"next_cursor\":null}")
                : ok(vendors)
        }
        try await withServer(scripted) { server in
            let grants = try await server.appGrants()
            #expect(grants.map(\.kind) == [.app, .other("kiosk")] && grants[0].vendors == [appVendor])
            #expect(grants[0].scopes == ["content:read"] && grants[0].origins == ["https://acme.test"])
            #expect(grants[0].status == "active" && grants[0].lastUsedAt == nil)
            let held = try await server.appVendors()
            #expect(held.map(\.vendor) == ["app.acme", "app.free"] && held[0].clientName == "Acme")
            #expect(held[1].clientID == nil)
            #expect(abs(held[0].claimedAt.timeIntervalSince1970 - 1_793_491_200.822) < 0.0005)
        }
    }

    @Test func narrowingSendsTheScopesAndWhatTheCallerSawAndGivingAVendorNamesTheClient() async throws {
        let scripted = ScriptedAuthServer { request in
            request.method == "PATCH"
                ? ok("{\"scopes\":[\"content:read\"],\"revoked_keys\":2}")
                : ok(
                    "{\"vendor\":\"app.acme\",\"client_id\":\"c9\",\"software_id\":null,\"client_name\":null,"
                        + "\"claimed_at\":\"2026-11-01T00:00:00Z\"}")
        }
        try await withServer(scripted) { server in
            let narrowed = try await server.narrow(grant: "grt_1", to: ["content:read"], expecting: ["content:read", "content:write"])
            #expect(narrowed == NarrowedGrant(scopes: ["content:read"], revokedKeys: 2))
            #expect(
                scripted.requests[0].json as NSDictionary == [
                    "scopes": ["content:read"], "expected_scopes": ["content:read", "content:write"],
                ])
            let given = try await server.give(vendor: appVendor, to: "c9", expecting: instance)
            #expect(given.clientID == "c9" && scripted.requests[1].method == "PUT")
            #expect(scripted.requests[1].path == "/app-vendors/app.acme" && scripted.requests[1].headers["X-Marfa-Instance-Id"] == instance)
            scripted.answer { _ in refused(409, "conflict") }
            #expect(await failure { try await server.narrow(grant: "grt_1", to: [], expecting: []) }?.ownerRefusal == .grantChanged)
            scripted.answer { _ in refused(404, "grant_not_found") }
            #expect(await failure { try await server.disconnect(grant: "x") }?.ownerRefusal == .grantNotFound)
            scripted.answer { _ in refused(404, "not_found") }
            #expect(await failure { try await server.appData(vendor: "app.none") }?.ownerRefusal == .appVendorNotFound)
        }
    }
}
