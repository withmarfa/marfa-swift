import Foundation
import Synchronization
import Testing

@testable import Marfa
@testable import MarfaAPI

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
        let scripted = ScriptedAuthServer { _ in ownerOK("{\"name\":\"August\",\"email\":null}") }
        try await withOwnerServer(scripted) { server in
            let profile = try await server.ownerProfile()
            #expect(
                profile.name == "August" && profile.username == nil && profile.email == nil && profile.avatar == nil)
            scripted.answer { _ in
                ownerOK(
                    "{\"name\":\"A\",\"username\":\"a\",\"email\":\"a@x.test\",\"avatar\":\"https://x.test/profile/avatar\"}"
                )
            }
            let full = try await server.ownerProfile()
            #expect(full.email == "a@x.test" && full.avatar == URL(string: "https://x.test/profile/avatar"))
            #expect(scripted.requests.map(\.path) == ["/profile", "/profile"])
        }
    }

    @Test func anUpdateSendsOnlyWhatChangedAndClearsAnEmailWithNull() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK("{\"name\":\"B\"}") }
        try await withOwnerServer(scripted) { server in
            _ = try await server.updateOwnerProfile(
                name: "B", email: .clear, removingAvatar: true, expecting: ownerInstance)
            let first = scripted.requests[0]
            #expect(first.method == "PATCH" && first.headers["X-Marfa-Instance-Id"] == ownerInstance)
            #expect(first.json as NSDictionary == ["name": "B", "email": NSNull(), "avatar": NSNull()])
            _ = try await server.updateOwnerProfile(username: "b", email: .set("b@x.test"))
            #expect(scripted.requests[1].json as NSDictionary == ["username": "b", "email": "b@x.test"])
            let empty = await ownerFailure { try await server.updateOwnerProfile() }
            if case .invalid? = empty {} else { Issue.record("an update with nothing to change was sent") }
            #expect(scripted.requests.count == 2)
        }
    }

    @Test func anAvatarOfTheWrongTypeOrOverTwoMebibytesIsRefusedBeforeItIsSent() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK("{}") }
        try await withOwnerServer(scripted) { server in
            for bad in [Data("GIF89a".utf8), Data(), png + Data(count: 2 * 1_048_576)] {
                let refusal = await ownerFailure { try await server.replaceOwnerAvatar(bad) }
                if case .invalid? = refusal {} else { Issue.record("an avatar the server would refuse was sent") }
            }
            #expect(scripted.requests.isEmpty)
            let exact = png + Data(count: 2 * 1_048_576 - png.count)
            _ = try await server.replaceOwnerAvatar(exact, expecting: ownerInstance)
            #expect(scripted.requests.first?.method == "PUT" && scripted.requests.first?.path == "/profile/avatar")
            #expect(scripted.requests.first?.body == exact)
            #expect(scripted.requests.first?.headers["Content-Type"] == "application/octet-stream")
        }
    }

    @Test func anAvatarIsReadWithItsFormatAndAnUnreadableOneIsRefused() async throws {
        let scripted = ScriptedAuthServer { _ in
            .raw(200, png, headers: ownerContract.merging(["Content-Type": "image/png"]) { $1 })
        }
        try await withOwnerServer(scripted) { server in
            let avatar = try await server.ownerAvatar()
            #expect(avatar.data == png && avatar.format == .png)
            scripted.answer { _ in .raw(200, Data("<html>".utf8), headers: ownerContract) }
            let refusal = await ownerFailure { try await server.ownerAvatar() }
            if case .decoding? = refusal {} else { Issue.record("a body that is not an image was read as an avatar") }
        }
    }

    @Test func aRefusalToWriteTheProfileIsTheKeyMissingPermission() async throws {
        let scripted = ScriptedAuthServer { _ in
            ownerRefused(403, "forbidden", details: ["required_scope": "profile:write"])
        }
        try await withOwnerServer(scripted) { server in
            let refusal = await ownerFailure { try await server.updateOwnerProfile(name: "x") }
            guard case .forbidden(_, _, let answer)? = refusal else {
                Issue.record("not forbidden")
                return
            }
            #expect(answer?.details?.object?["required_scope"]?.string == "profile:write")
        }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct OwnerSignInCallsTests {
    @Test func signInsReadWithDatesKindsAndAnUnknownKindKept() async throws {
        let scripted = ScriptedAuthServer { _ in
            ownerOK(
                "{\"data\":[\(signInJSON),"
                    + signInJSON.replacingOccurrences(of: "\"kind\":\"app\"", with: "\"kind\":\"watch\"")
                    .replacingOccurrences(of: "\"s1\"", with: "\"s2\"") + "],\"next_cursor\":null}")
        }
        try await withOwnerServer(scripted) { server in
            let list = try await server.signIns()
            #expect(list.map(\.kind) == [.app, .other("watch")] && list.map(\.id) == ["s1", "s2"])
            #expect(list[0].createdAt == Date(timeIntervalSince1970: 1_795_255_200) && list[0].lastUsedAt == nil)
            #expect(list[0].expiresAt == Date(timeIntervalSince1970: 1_797_847_200))
            #expect(list[0].clientIP == "203.0.113.9" && list[0].userAgent == nil)
            scripted.answer { _ in ownerOK("{\"data\":[],\"next_cursor\":null}") }
            #expect(try await server.signIns().isEmpty)
        }
    }

    @Test func renamingAndEndingSendTheirQueryAndAnEndingNamesWhatStillUsesAVendor() async throws {
        let scripted = ScriptedAuthServer { request in
            request.method == "PATCH"
                ? ownerOK(signInJSON)
                : ownerOK(
                    "{\"ok\":true,\"data\":[{\"vendor\":\"reader\",\"still_used_by\":"
                        + "[{\"client_id\":\"c2\",\"name\":\"Other\",\"signed_in\":true,\"keys\":2}]}]}")
        }
        try await withOwnerServer(scripted) { server in
            let renamed = try await server.rename(signIn: "s1", to: "Reader", expecting: ownerInstance)
            #expect(renamed.id == "s1" && sent(scripted.requests[0]) == "{\"name\":\"Reader\"}")
            let ending = try await server.end(signIn: "s1", revokingKeys: true, data: .remove(.ownerConfirmed))
            #expect(scripted.requests[1].path == "/owner/sign-ins/s1")
            #expect(scripted.requests[1].query?.contains("revoke_keys=true") == true)
            #expect(scripted.requests[1].query?.contains("remove_data=true") == true)
            #expect(ending.vendorsStillInUse.first?.vendor == "reader")
            #expect(
                ending.vendorsStillInUse.first?.users == [
                    .init(clientID: "c2", name: "Other", isSignedIn: true, keys: 2)
                ])
            _ = try await server.end(signIn: "s1")
            #expect(scripted.requests[2].query == nil)
        }
    }

    @Test func endingAllOfAKindEndsEachAndReportsWhichFailed() async throws {
        let scripted = ScriptedAuthServer { request in
            switch (request.method, request.path) {
            case ("GET", _):
                ownerOK(
                    "{\"data\":["
                        + ["a", "b", "c"].map {
                            signInJSON.replacingOccurrences(of: "\"s1\"", with: "\"\($0)\"")
                        }.joined(separator: ",")
                        + ",\(signInJSON.replacingOccurrences(of: "\"s1\"", with: "\"k\"").replacingOccurrences(of: "\"app\"", with: "\"key\""))"
                        + "],\"next_cursor\":null}")
            case (_, "/owner/sign-ins/b"): ownerRefused(404, "sign_in_not_found")
            default: ownerOK("{\"ok\":true}")
            }
        }
        try await withOwnerServer(scripted) { server in
            let result = try await server.endSignIns(ofKind: .app, keeping: ["c"])
            #expect(result.ended == ["a"])
            #expect(result.failed.map(\.id) == ["b"] && result.failed.first?.error.ownerRefusal == .signInNotFound)
            #expect(
                scripted.requests.filter { $0.method == "DELETE" }.map(\.path) == [
                    "/owner/sign-ins/a", "/owner/sign-ins/b",
                ])
        }
    }

    @Test func aMissingSignInAndAConfirmationNeededAreTyped() async throws {
        let scripted = ScriptedAuthServer { _ in ownerRefused(404, "sign_in_not_found") }
        try await withOwnerServer(scripted) { server in
            #expect(await ownerFailure { try await server.end(signIn: "x") }?.ownerRefusal == .signInNotFound)
            #expect(await ownerFailure { try await server.end(signIn: "") }?.ownerRefusal == nil)
            scripted.answer { _ in
                .json(
                    401, ["error": ["code": "insufficient_user_authentication", "message": "sign in again"]],
                    headers: ownerContract.merging([
                        "WWW-Authenticate": #"Bearer error="insufficient_user_authentication", max_age="300""#
                    ]) { $1 })
            }
            let refusal = await ownerFailure { try await server.deleteOwnerPasskey(id: "p1") }
            guard case .confirmationRequired(let maxAge, _, _)? = refusal else {
                Issue.record("not a confirmation: \(String(describing: refusal))")
                return
            }
            #expect(maxAge == 300)
        }
    }

    @Test func aRateLimitCarriesItsRetryAfter() async throws {
        let scripted = ScriptedAuthServer { _ in ownerRefused(429, "rate_limited", headers: ["Retry-After": "30"]) }
        try await withOwnerServer(scripted) { server in
            let refusal = await ownerFailure { try await server.signIns() }
            guard case .rateLimited(_, _, let seconds, _)? = refusal else {
                Issue.record("not limited")
                return
            }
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
            case ("GET", "/owner/passkeys"): ownerOK("{\"data\":[\(passkey)],\"next_cursor\":null}")
            case ("GET", _): ownerOK("{\"url\":\"https://x.test/passkeys/add\"}")
            case ("PATCH", _): ownerOK(passkey.replacingOccurrences(of: "null,\"created", with: "\"Mac\",\"created"))
            default: ownerOK("{\"ok\":true}")
            }
        }
        try await withOwnerServer(scripted) { server in
            let listed = try await server.ownerPasskeys()
            #expect(listed.map(\.id) == ["p1"] && listed[0].name == nil && listed[0].lastUsedAt == nil)
            #expect(try await server.rename(passkey: "p1", to: "Mac", expecting: ownerInstance).name == "Mac")
            try await server.deleteOwnerPasskey(id: "p1", expecting: ownerInstance)
            #expect(try await server.passkeyAddURL() == URL(string: "https://x.test/passkeys/add"))
            #expect(
                scripted.requests.map { "\($0.method) \($0.path)" } == [
                    "GET /owner/passkeys", "PATCH /owner/passkeys/p1", "DELETE /owner/passkeys/p1",
                    "GET /owner/passkeys/add-url",
                ])
            #expect(scripted.requests[2].headers["X-Marfa-Instance-Id"] == ownerInstance)
        }
    }

    @Test func aMissingPasskeyIsTyped() async throws {
        let scripted = ScriptedAuthServer { _ in ownerRefused(404, "passkey_not_found") }
        try await withOwnerServer(scripted) { server in
            #expect(
                await ownerFailure { try await server.rename(passkey: "x", to: "y") }?.ownerRefusal == .passkeyNotFound)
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
        let scripted = ScriptedAuthServer { _ in ownerOK(keyJSON) }
        try await withOwnerServer(scripted) { server in
            let key = try await server.currentKey()
            #expect(scripted.requests.first?.path == "/keys/current")
            #expect(key.permissions == [.itemsPurge, .keysMint, .connectorsHost, .other("time.travel")])
            #expect(key.typePermissions == ["core.note": .write, "core.secret": .none, "core.future": .other("admin")])
            #expect(key.defaultTier == .library && key.sources == ["backup", "sync"] && key.oauthClientID == "c1")
            #expect(key.createdAt == Date(timeIntervalSince1970: 1_795_255_200) && key.lastUsedAt == nil)
            #expect(key.expiresAt == Date(timeIntervalSince1970: 1_797_847_200))
            #expect(key.enforcementOverride?.object?["strict_mode"] != nil && key.metadataPermissions.isEmpty)
            scripted.answer { _ in ownerOK(keyJSON.replacingOccurrences(of: "\"library\"", with: "\"archive\"")) }
            #expect(try await server.currentKey().defaultTier == .other("archive"))
        }
    }

    @Test func listingAnEmptyPageGivesNoKeys() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK("{\"data\":[],\"next_cursor\":null}") }
        try await withOwnerServer(scripted) { server in
            let none = try await server.apiKeys()
            #expect(none.isEmpty)
            scripted.answer { _ in ownerOK("{\"data\":[\(keyJSON)],\"next_cursor\":null}") }
            let one = try await server.apiKeys()
            #expect(one.map(\.id) == ["k1"])
        }
    }

    @Test func aCreatedKeyShowsItsSecretOnceAndNeverWhenPrinted() async throws {
        let created = keyJSON.replacingOccurrences(
            of: "{\"id\":\"k1\",", with: "{\"id\":\"k1\",\"key\":\"mk_s3cr3t-value\",")
        let scripted = ScriptedAuthServer { _ in ownerOK(created, status: 201) }
        try await withOwnerServer(scripted) { server in
            let made = try await server.createKey(
                NewAPIKey(
                    label: "Backup", source: "backup", sources: ["backup"], permissions: [.itemsPurge],
                    defaultTier: .feed, typePermissions: ["core.note": .write], profilePermissions: ["name": .read],
                    expiresAt: Date(timeIntervalSince1970: 1_797_847_200), ownerKey: true),
                expecting: ownerInstance)
            #expect(made.secret == "mk_s3cr3t-value" && made.key.id == "k1")
            let sentBody = try #require(scripted.requests.first).json
            #expect(sentBody["label"] as? String == "Backup" && sentBody["owner_key"] as? Bool == true)
            #expect(
                sentBody["permissions"] as? [String] == ["items.purge"] && sentBody["default_tier"] as? String == "feed"
            )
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
        let scripted = ScriptedAuthServer { _ in ownerOK(keyJSON, status: 201) }
        try await withOwnerServer(scripted) { server in
            for new in [NewAPIKey(label: "", source: "s"), NewAPIKey(label: "l", source: "")] {
                let refusal = await ownerFailure { try await server.createKey(new) }
                if case .invalid? = refusal {} else { Issue.record("a key the server would refuse was sent") }
            }
            #expect(scripted.requests.isEmpty)
        }
    }

    @Test func aSourceAnotherKeyHoldsIsTypedAndAGrantConflictIsNot() async throws {
        let scripted = ScriptedAuthServer { _ in ownerRefused(409, "conflict", details: ["source": "backup"]) }
        try await withOwnerServer(scripted) { server in
            #expect(
                await ownerFailure { try await server.createKey(NewAPIKey(label: "l", source: "backup")) }?.ownerRefusal
                    == .keySourceTaken(source: "backup"))
            scripted.answer { _ in ownerRefused(409, "conflict") }
            #expect(
                await ownerFailure { try await server.createKey(NewAPIKey(label: "l", source: "backup")) }?.ownerRefusal
                    == .changedDuringCall)
        }
    }

    @Test func anUpdateSendsOnlyWhatChangesAndRevokingSendsADelete() async throws {
        let scripted = ScriptedAuthServer { request in
            request.method == "DELETE" ? ownerOK("{\"ok\":true}") : ownerOK(keyJSON)
        }
        try await withOwnerServer(scripted) { server in
            _ = try await server.update(
                key: "k1",
                APIKeyChanges(
                    label: "New", enforcementOverride: .clear, expiresAt: .clear, narrowOnly: true),
                expecting: ownerInstance)
            #expect(scripted.requests[0].method == "PATCH" && scripted.requests[0].path == "/keys/k1")
            #expect(
                scripted.requests[0].json as NSDictionary == [
                    "label": "New", "expires_at": NSNull(), "enforcement_override": NSNull(), "narrow_only": true,
                ])
            try await server.revoke(key: "k1", expecting: ownerInstance)
            #expect(scripted.requests[1].method == "DELETE" && scripted.requests[1].path == "/keys/k1")
            let empty = await ownerFailure { try await server.update(key: "k1", APIKeyChanges()) }
            if case .invalid? = empty {} else { Issue.record("an update of nothing was sent") }
        }
    }

    @Test func aMissingKeyAndAMissingPermissionAreTyped() async throws {
        let scripted = ScriptedAuthServer { _ in ownerRefused(404, "key_not_found") }
        try await withOwnerServer(scripted) { server in
            #expect(await ownerFailure { try await server.revoke(key: "x") }?.ownerRefusal == .keyNotFound)
            scripted.answer { _ in ownerRefused(403, "forbidden", details: ["required_scope": "keys.mint"]) }
            guard case .forbidden(_, _, let answer)? = await ownerFailure({ try await server.apiKeys() }) else {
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
        headers: ownerContract)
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
        try await withOwnerServer(scripted) { server in
            let result = try await server.removeAppData(vendor: appVendor, .ownerConfirmed, expecting: ownerInstance)
            #expect(result.isComplete && result.removedItems == 2500 && result.removedTypes == 3)
            let sent = scripted.requests(to: appDataPath)
            #expect(sent.count == 3)
            #expect(sent.allSatisfy { $0.method == "DELETE" && $0.headers["X-Marfa-Instance-Id"] == ownerInstance })
        }
    }

    @Test func aFailureAfterAPageIsReturnedWithWhatTheServerAnsweredAndIsNotComplete() async throws {
        let scripted = ScriptedAuthServer()
        pages(scripted, [removal(removed: 1000, types: 0, remaining: 200), ownerRefused(409, "type_in_use")])
        try await withOwnerServer(scripted) { server in
            let result = try await server.removeAppData(vendor: appVendor, .ownerConfirmed)
            #expect(!result.isComplete && result.removedItems == 1000 && result.remainingItems == 200)
            #expect(result.stoppedBy?.ownerRefusal == .typeInUse)
            #expect(scripted.requests(to: appDataPath).count == 2)
        }
    }

    @Test func aRefusalOfTheFirstCallIsThrownAndAFirstCallOverTheCapIsTyped() async throws {
        let scripted = ScriptedAuthServer()
        pages(scripted, [ownerRefused(403, "forbidden")])
        try await withOwnerServer(scripted) { server in
            let error = await ownerFailure { try await server.removeAppData(vendor: appVendor, .ownerConfirmed) }
            #expect(error?.code() == "forbidden")
            #expect(scripted.requests(to: appDataPath).count == 1)
            scripted.answer { _ in ownerRefused(400, "bulk_cap_exceeded", details: ["cap": 1000]) }
            let capped = await ownerFailure {
                try await server.disconnect(grant: "grt_1", data: .remove(.ownerConfirmed))
            }
            #expect(capped?.ownerRefusal == .bulkCapExceeded(cap: 1000), "\(String(describing: capped))")
        }
    }

    @Test func aServerThatRemovesNothingWhileItemsAreLeftStopsTheLoop() async throws {
        let scripted = ScriptedAuthServer()
        pages(scripted, [removal(removed: 0, types: 0, remaining: 7)])
        try await withOwnerServer(scripted) { server in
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
                      "web_url":"https://marfa.example/i/itm_1","app_url":"marfa://ownerInstance-1/itm_1"},
                     {"id":"itm_2","type":"app.acme.note","version":3,"name":"Two","source":"acme",
                      "state":"frozen","created_at":"2026-11-01T00:00:00Z",
                      "web_url":"https://marfa.example/i/itm_2","app_url":"marfa://ownerInstance-1/itm_2"}],
             "next_cursor":"c2"}
            """
        let scripted = ScriptedAuthServer { _ in ownerOK(page) }
        try await withOwnerServer(scripted) { server in
            let answer = try await server.appData(vendor: appVendor, after: "c1", limit: 10)
            #expect(answer.types == [.init(type: "app.acme.note", active: 1, archived: 0, trashed: 1)])
            #expect(answer.items.map(\.state) == [.trashed, .other("frozen")] && answer.next == "c2")
            #expect(answer.items[0].createdAt == Date(timeIntervalSince1970: 1_793_491_200.5))
            #expect(answer.items[0].webURL == URL(string: "https://marfa.example/i/itm_1"))
            #expect(answer.clientID == "client-1")
            let sentQuery = Set((scripted.requests[0].query ?? "").split(separator: "&").map(String.init))
            #expect(sentQuery == ["limit=10", "cursor=c1"])
            scripted.answer { _ in
                ownerOK("{\"vendor\":\"app.acme\",\"client_id\":null,\"types\":[],\"data\":[],\"next_cursor\":null}")
            }
            let empty = try await server.appData(vendor: appVendor)
            #expect(empty.items.isEmpty && empty.types.isEmpty && empty.next == nil && empty.clientID == nil)
            let tooMany = await ownerFailure { try await server.appData(vendor: appVendor, limit: 201) }
            if case .invalid? = tooMany {} else { Issue.record("a page over the limit was sent") }
        }
    }

    @Test(arguments: [false, true])
    func aDisconnectKeepsTheDataUnlessTheOwnerConfirmedRemovingIt(removing: Bool) async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK("{\"ok\":true}") }
        try await withOwnerServer(scripted) { server in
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

    @Test func aDisconnectNamesTheInstanceAndAnotherInstanceEndsNothing() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK("{\"ok\":true}") }
        try await withOwnerServer(scripted) { server in
            try await server.disconnect(
                grant: "grt_1", revokingKeys: true, data: .remove(.ownerConfirmed), expecting: ownerInstance)
            let sent = try #require(scripted.requests(to: "/grants/grt_1").first)
            #expect(sent.method == "DELETE" && sent.headers["X-Marfa-Instance-Id"] == ownerInstance)

            scripted.answer { _ in ownerRefused(409, "instance_changed") }
            let refused = await ownerFailure {
                try await server.disconnect(
                    grant: "grt_1", revokingKeys: true, data: .remove(.ownerConfirmed), expecting: ownerInstance)
            }
            if case .instanceChanged? = refused {} else { Issue.record("\(String(describing: refused))") }
            #expect(scripted.requests.count == 2)

            scripted.answer { _ in ownerOK("{\"ok\":true}") }
            try await server.disconnect(grant: "grt_1")
            #expect(scripted.requests.last?.headers["X-Marfa-Instance-Id"] == nil)
        }
    }

    @Test func aDisconnectByDefaultSendsNeitherChoice() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK("{\"ok\":true}") }
        try await withOwnerServer(scripted) { server in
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
                ? ownerOK(
                    "{\"data\":[\(grantJSON),\(grantJSON.replacingOccurrences(of: "\"app\",", with: "\"kiosk\","))],\"next_cursor\":null}"
                )
                : ownerOK(vendors)
        }
        try await withOwnerServer(scripted) { server in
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
                ? ownerOK("{\"scopes\":[\"content:read\"],\"revoked_keys\":2}")
                : ownerOK(
                    "{\"vendor\":\"app.acme\",\"client_id\":\"c9\",\"software_id\":null,\"client_name\":null,"
                        + "\"claimed_at\":\"2026-11-01T00:00:00Z\"}")
        }
        try await withOwnerServer(scripted) { server in
            let narrowed = try await server.narrow(
                grant: "grt_1", to: ["content:read"], expecting: ["content:read", "content:write"])
            #expect(narrowed == NarrowedGrant(scopes: ["content:read"], revokedKeys: 2))
            #expect(
                scripted.requests[0].json as NSDictionary == [
                    "scopes": ["content:read"], "expected_scopes": ["content:read", "content:write"],
                ])
            let given = try await server.give(vendor: appVendor, to: "c9", expecting: ownerInstance)
            #expect(given.clientID == "c9" && scripted.requests[1].method == "PUT")
            #expect(
                scripted.requests[1].path == "/app-vendors/app.acme"
                    && scripted.requests[1].headers["X-Marfa-Instance-Id"] == ownerInstance)
            scripted.answer { _ in ownerRefused(409, "conflict") }
            #expect(
                await ownerFailure { try await server.narrow(grant: "grt_1", to: [], expecting: []) }?.ownerRefusal
                    == .changedDuringCall)
            scripted.answer { _ in ownerRefused(404, "grant_not_found") }
            #expect(await ownerFailure { try await server.disconnect(grant: "x") }?.ownerRefusal == .grantNotFound)
            scripted.answer { _ in ownerRefused(404, "not_found") }
            #expect(
                await ownerFailure { try await server.appData(vendor: "app.none") }?.ownerRefusal == .appVendorNotFound)
        }
    }
}

private let edgeTypeJSON = """
    {"id":"app.acme.cites","label":"Cites","reverse_label":"Cited by","cardinality":"many-to-many",
     "from_type_constraints":["core.note"],"to_type_constraints":["*"],"cascade_on_delete":"orphan",
     "property_schema":{"page":{"type":"integer","required":true},"kind":{"type":"string","enum_values":["a","b"]}},
     "reverse_name":"cited-by","written_from":"to","shipped":false,"acyclic":true,"flat":false,"count":4}
    """

@Suite(.timeLimit(.minutes(1)))
struct EdgeTypeCallsTests {
    @Test func edgeTypesReadAsTheCatalogModelWithTheirPropertiesAndAnEmptyListIsEmpty() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK("{\"data\":[\(edgeTypeJSON)],\"next_cursor\":null}") }
        try await withOwnerServer(scripted) { server in
            let types = try await server.edgeTypes()
            let edge = try #require(types.first)
            #expect(edge.id == "app.acme.cites" && edge.label == "Cites" && edge.reverseLabel == "Cited by")
            #expect(edge.cardinality == "many-to-many" && edge.writtenFrom == .to && edge.acyclic && !edge.flat)
            #expect(edge.fromTypeConstraints == ["core.note"] && edge.reverseName == "cited-by")
            #expect(edge.properties.map(\.name) == ["page", "kind"] && edge.properties[0].required)
            #expect(edge.properties[0].type == "integer" && edge.properties[1].required == false)
            scripted.answer { _ in ownerOK("{\"data\":[],\"next_cursor\":null}") }
            #expect(try await server.edgeTypes().isEmpty)
            scripted.answer { _ in
                ownerOK(
                    "{\"data\":[\(edgeTypeJSON.replacingOccurrences(of: "\"to\"", with: "\"sideways\""))],\"next_cursor\":null}"
                )
            }
            let failed = await ownerFailure { try await server.edgeTypes() }
            if case .decoding? = failed {} else { Issue.record("an unknown writtenFrom was read") }
        }
    }

    @Test func registeringSendsTheDefinitionAndTellsANewTypeFromAnExistingOne() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK(edgeTypeJSON, status: 201) }
        try await withOwnerServer(scripted) { server in
            let made = try await server.register(
                edgeType: NewEdgeType(
                    id: "app.acme.cites", label: "Cites", reverseLabel: "Cited by", cardinality: .manyToMany,
                    fromTypeConstraints: ["core.note"], cascadeOnDelete: .orphan, writtenFrom: .to,
                    evolveConstraints: true),
                expecting: ownerInstance)
            #expect(made.isNew && made.edgeType.id == "app.acme.cites")
            #expect(
                scripted.requests[0].json as NSDictionary == [
                    "id": "app.acme.cites", "label": "Cites", "reverse_label": "Cited by",
                    "cardinality": "many-to-many", "from_type_constraints": ["core.note"],
                    "cascade_on_delete": "orphan", "written_from": "to", "evolve_constraints": true,
                ])
            scripted.answer { _ in ownerOK(edgeTypeJSON) }
            #expect(
                try await server.register(edgeType: NewEdgeType(id: "app.acme.cites", cardinality: .oneToOne)).isNew
                    == false)
            let empty = await ownerFailure {
                try await server.register(edgeType: NewEdgeType(id: "", cardinality: .oneToOne))
            }
            if case .invalid? = empty {} else { Issue.record("an edge type with no ID was sent") }
        }
    }

    @Test func deletingSendsForceAndTypesTheRefusals() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK("{\"ok\":true}") }
        try await withOwnerServer(scripted) { server in
            try await server.delete(edgeType: "app.acme.cites", force: true, expecting: ownerInstance)
            #expect(scripted.requests[0].method == "DELETE" && scripted.requests[0].query == "force=true")
            try await server.delete(edgeType: "app.acme.cites")
            #expect(scripted.requests[1].query == nil)
            scripted.answer { _ in ownerRefused(409, "edge_type_in_use") }
            #expect(await ownerFailure { try await server.delete(edgeType: "x") }?.ownerRefusal == .edgeTypeInUse)
            scripted.answer { _ in ownerRefused(404, "edge_type_not_found") }
            #expect(await ownerFailure { try await server.delete(edgeType: "x") }?.ownerRefusal == .edgeTypeNotFound)
        }
    }

    @Test func aFolderRevokedTwiceIsAnInvalidTransition() async throws {
        let scripted = ScriptedAuthServer { _ in ownerRefused(400, "invalid_transition") }
        try await withOwnerServer(scripted) { server in
            let refusal = await ownerFailure {
                try await server.send("POST", "/folders/f1/revoke", timeout: .seconds(5))
            }
            #expect(refusal?.ownerRefusal == .invalidTransition)
        }
    }
}

private let webhookJSON = """
    {"id":"w1","url":"https://hooks.example/in","events":["item.created","item.future"],"type_filter":null,
     "secret":"REDACTED","active":true,"version":3,"created_at":"2026-11-21T10:00:00.000Z",
     "updated_at":"2026-11-21T10:00:00Z"}
    """

private let secretValue = String(repeating: "s", count: 40)

private let deliveryJSON = """
    {"id":"d1","status":"failed","webhook_id":"w1","event_type":"item.created","status_code":502,"attempt":3,
     "succeeded":false,"error":"bad gateway","created_at":"2026-11-21T10:00:00Z"}
    """

@Suite(.timeLimit(.minutes(1)))
struct WebhookCallsTests {
    @Test func aCreatedWebhookShowsItsSecretOnceAndNeverWhenPrinted() async throws {
        let scripted = ScriptedAuthServer { _ in
            ownerOK(webhookJSON.replacingOccurrences(of: "REDACTED", with: secretValue), status: 201)
        }
        try await withOwnerServer(scripted) { server in
            let made = try await server.createWebhook(
                url: URL(string: "https://hooks.example/in")!, events: [.itemCreated, .edgeDeleted],
                typeFilter: "core.note", secret: secretValue, expecting: ownerInstance)
            #expect(made.secret == secretValue && made.webhook.id == "w1" && made.webhook.version == 3)
            #expect(made.webhook.events == [.itemCreated, .other("item.future")] && made.webhook.isActive)
            #expect(made.webhook.typeFilter == nil && made.webhook.maker == nil)
            #expect(
                scripted.requests[0].json as NSDictionary == [
                    "url": "https://hooks.example/in", "events": ["item.created", "edge.deleted"],
                    "type_filter": "core.note", "secret": secretValue,
                ])
            var dumped = ""
            dump(made, to: &dumped)
            for text in [String(describing: made), String(reflecting: made), "\(made)", dumped] {
                #expect(!text.contains(secretValue) && !text.contains("sssss"))
            }
            #expect(String(describing: made).contains("w1"))
        }
    }

    @Test func aWebhookNeedsEventsAndASecretOfAtLeast32CharactersAndANoSecretIsLeftToTheServer() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK(webhookJSON, status: 201) }
        try await withOwnerServer(scripted) { server in
            let url = URL(string: "https://hooks.example/in")!
            let none = await ownerFailure { try await server.createWebhook(url: url, events: []) }
            let short = await ownerFailure {
                try await server.createWebhook(url: url, events: [.itemCreated], secret: "short")
            }
            for refusal in [none, short] {
                if case .invalid? = refusal {} else { Issue.record("sent a webhook the server refuses") }
            }
            #expect(scripted.requests.isEmpty)
            _ = try await server.createWebhook(url: url, events: [.itemCreated])
            #expect(scripted.requests[0].json["secret"] == nil && scripted.requests[0].json["type_filter"] == nil)
        }
    }

    @Test func aPrivateAddressRefusalIsTypedAndPointsAtTheInstanceSetting() async throws {
        let scripted = ScriptedAuthServer { _ in
            ownerRefused(
                400, "validation_error",
                message: "the address is not public; the owner can set allow_private_addresses")
        }
        try await withOwnerServer(scripted) { server in
            let refusal = await ownerFailure {
                try await server.createWebhook(url: URL(string: "http://192.168.1.2/in")!, events: [.itemCreated])
            }
            #expect(refusal?.ownerRefusal == .privateAddressRefused)
            scripted.answer { _ in ownerRefused(400, "validation_error", message: "events must name a known event") }
            let other = await ownerFailure {
                try await server.createWebhook(url: URL(string: "https://x.test/in")!, events: [.itemCreated])
            }
            #expect(other?.ownerRefusal == nil)
        }
    }

    @Test func webhooksReadWithTheirMakerAndAnUnknownMakerKindIsKept() async throws {
        let listed = webhookJSON.dropLast() + ",\"maker\":{\"kind\":\"key\",\"id\":\"k1\",\"name\":null}}"
        let other = webhookJSON.dropLast() + ",\"maker\":{\"kind\":\"robot\",\"id\":\"r1\",\"name\":\"R\"}}"
        let scripted = ScriptedAuthServer { _ in ownerOK("{\"data\":[\(listed),\(other)],\"next_cursor\":null}") }
        try await withOwnerServer(scripted) { server in
            let hooks = try await server.webhooks()
            #expect(
                hooks.map(\.maker) == [
                    .init(kind: .key, id: "k1", name: nil), .init(kind: .other("robot"), id: "r1", name: "R"),
                ])
            scripted.answer { _ in ownerOK(String(listed)) }
            #expect(try await server.webhook(id: "w1").id == "w1" && scripted.requests.last?.path == "/webhooks/w1")
            scripted.answer { _ in ownerOK("{\"data\":[],\"next_cursor\":null}") }
            #expect(try await server.webhooks().isEmpty)
        }
    }

    @Test func anUpdateNamesTheVersionAndOnlyWhatChangedAndAStaleVersionIsTypedWithTheCurrentOne() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK(webhookJSON) }
        try await withOwnerServer(scripted) { server in
            _ = try await server.updateWebhook(
                id: "w1", version: 3, url: URL(string: "https://hooks.example/new")!, typeFilter: .clear,
                isActive: false,
                expecting: ownerInstance)
            #expect(
                scripted.requests[0].json as NSDictionary == [
                    "version": 3, "url": "https://hooks.example/new", "type_filter": NSNull(), "active": false,
                ])
            scripted.answer { _ in ownerRefused(409, "version_conflict", details: ["version": 5]) }
            #expect(
                await ownerFailure { try await server.updateWebhook(id: "w1", version: 3, isActive: true) }?
                    .ownerRefusal
                    == .changedSinceRead(currentVersion: 5))
            let none = await ownerFailure { try await server.updateWebhook(id: "w1", version: 3, events: []) }
            if case .invalid? = none {} else { Issue.record("an update with no events was sent") }
        }
    }

    @Test func replacingTheSecretAndDeletingAndTheMissingWebhook() async throws {
        let scripted = ScriptedAuthServer { request in
            request.method == "DELETE"
                ? ownerOK("{\"ok\":true}")
                : ownerOK(webhookJSON.replacingOccurrences(of: "REDACTED", with: secretValue))
        }
        try await withOwnerServer(scripted) { server in
            let replaced = try await server.replaceWebhookSecret(
                id: "w1", secret: secretValue, version: 3, expecting: ownerInstance)
            #expect(replaced.secret == secretValue && scripted.requests[0].path == "/webhooks/w1/secret")
            #expect(scripted.requests[0].json as NSDictionary == ["secret": secretValue, "version": 3])
            _ = try await server.replaceWebhookSecret(id: "w1")
            #expect(scripted.requests[1].body.isEmpty || sent(scripted.requests[1]) == "{}")
            try await server.deleteWebhook(id: "w1")
            #expect(scripted.requests[2].method == "DELETE")
            scripted.answer { _ in ownerRefused(404, "webhook_not_found") }
            #expect(await ownerFailure { try await server.deleteWebhook(id: "x") }?.ownerRefusal == .webhookNotFound)
        }
    }

    @Test func deliveriesPageAndAnUnknownStatusIsKeptAndARedeliveryRefusalSaysWhy() async throws {
        let scripted = ScriptedAuthServer { request in
            request.method == "POST"
                ? ownerOK(deliveryJSON.replacingOccurrences(of: "failed", with: "pending"), status: 202)
                : ownerOK(
                    "{\"data\":[\(deliveryJSON),\(deliveryJSON.replacingOccurrences(of: "failed", with: "parked"))],\"next_cursor\":\"n2\"}"
                )
        }
        try await withOwnerServer(scripted) { server in
            let page = try await server.webhookDeliveries(id: "w1", after: "n1", limit: 5)
            #expect(page.deliveries.map(\.status) == [.failed, .other("parked")] && page.next == "n2")
            #expect(
                page.deliveries[0].statusCode == 502 && page.deliveries[0].attempt == 3
                    && page.deliveries[0].error == "bad gateway")
            #expect(page.deliveries[0].event == .itemCreated)
            #expect(
                Set((scripted.requests[0].query ?? "").split(separator: "&").map(String.init)) == [
                    "limit=5", "cursor=n1",
                ])
            let again = try await server.redeliver(delivery: "d1", ofWebhook: "w1", expecting: ownerInstance)
            #expect(again.status == .pending && scripted.requests[1].path == "/webhooks/w1/deliveries/d1/redeliver")
            for (reason, expected) in [
                ("webhook_inactive", WebhookRedeliveryReason.webhookInactive),
                ("credential_unavailable", .credentialUnavailable), ("delivery_not_failed", .deliveryNotFailed),
                ("delivery_expired", .deliveryExpired), ("backlog_full", .backlogFull), ("odd", .other("odd")),
            ] {
                scripted.answer { _ in ownerRefused(409, "conflict", details: ["reason": reason]) }
                #expect(
                    await ownerFailure { try await server.redeliver(delivery: "d1", ofWebhook: "w1") }?.ownerRefusal
                        == .redeliveryRefused(reason: expected))
            }
            scripted.answer { _ in ownerOK("{\"data\":[],\"next_cursor\":null}") }
            #expect(try await server.webhookDeliveries(id: "w1").deliveries.isEmpty)
        }
    }

    @Test func aRateLimitedCallCarriesItsRetryAfter() async throws {
        let scripted = ScriptedAuthServer { _ in ownerRefused(429, "rate_limited", headers: ["Retry-After": "12"]) }
        try await withOwnerServer(scripted) { server in
            guard case .rateLimited(_, _, let seconds, _)? = await ownerFailure({ try await server.webhooks() }) else {
                Issue.record("not limited")
                return
            }
            #expect(seconds == 12)
        }
    }
}

private let endpointJSON = """
    {"id":"e1","connector_id":"c1","label":null,"duplicate_header":"X-Event-Id","path":"/hooks/c1/abc",
     "created_at":"2026-11-21T10:00:00Z","retired_at":null}
    """

private let inboundJSON = """
    {"id":"i1","endpoint_id":"e1","received_at":"2026-11-21T10:00:00.250Z","method":"POST","query":"a=1",
     "headers":[["content-type","application/json"],["x-event-id","7"]],"size":12,"sha256":"abc",
     "duplicate_of":{"id":"i0","outcome":null},"handled_at":null,"outcome":null}
    """

@Suite(.timeLimit(.minutes(1)))
struct InboundWebhookCallsTests {
    @Test func endpointsAreCreatedListedAndRetiredWithTheirPath() async throws {
        let scripted = ScriptedAuthServer { request in
            switch request.method {
            case "POST": ownerOK(endpointJSON, status: 201)
            case "DELETE":
                ownerOK(
                    endpointJSON.replacingOccurrences(
                        of: "\"retired_at\":null", with: "\"retired_at\":\"2026-11-22T00:00:00Z\""))
            default: ownerOK("{\"data\":[\(endpointJSON)],\"next_cursor\":null}")
            }
        }
        try await withOwnerServer(scripted) { server in
            let made = try await server.createInboundEndpoint(
                connector: "c1", label: "Stripe", duplicateHeader: "X-Event-Id", expecting: ownerInstance)
            #expect(made.path == "/hooks/c1/abc" && made.duplicateHeader == "X-Event-Id" && made.retiredAt == nil)
            #expect(scripted.requests[0].json as NSDictionary == ["label": "Stripe", "duplicate_header": "X-Event-Id"])
            #expect(try await server.inboundEndpoints(connector: "c1").map(\.id) == ["e1"])
            let retired = try await server.retire(inboundEndpoint: "e1", ofConnector: "c1", expecting: ownerInstance)
            #expect(retired.retiredAt == Date(timeIntervalSince1970: 1_795_305_600))
            #expect(scripted.requests[2].path == "/connectors/c1/endpoints/e1")
            let bad = await ownerFailure {
                try await server.createInboundEndpoint(connector: "c1", duplicateHeader: "bad header")
            }
            if case .invalid? = bad {} else { Issue.record("a header name with a space was sent") }
            scripted.answer { _ in ownerRefused(404, "endpoint_not_found") }
            #expect(
                await ownerFailure { try await server.retire(inboundEndpoint: "x", ofConnector: "c1") }?.ownerRefusal
                    == .endpointNotFound)
            scripted.answer { _ in ownerRefused(404, "connector_not_found") }
            #expect(
                await ownerFailure { try await server.inboundEndpoints(connector: "x") }?.connectorRefusal
                    == .connectorNotFound)
        }
    }

    @Test func deliveriesReadWithTheirQueryAndAnUnknownOutcomeIsKept() async throws {
        let handled = inboundJSON.replacingOccurrences(of: "\"outcome\":null}", with: "\"outcome\":\"shelved\"}")
            .replacingOccurrences(of: "\"handled_at\":null", with: "\"handled_at\":\"2026-11-21T10:01:00Z\"")
        let scripted = ScriptedAuthServer { _ in ownerOK("{\"data\":[\(inboundJSON),\(handled)],\"next_cursor\":null}")
        }
        try await withOwnerServer(scripted) { server in
            let page = try await server.inboundDeliveries(
                connector: "c1", state: .any, endpointID: "e1", after: "n1", limit: 10)
            #expect(
                Set((scripted.requests[0].query ?? "").split(separator: "&").map(String.init))
                    == ["state=any", "endpoint_id=e1", "limit=10", "cursor=n1"])
            #expect(page.next == nil && page.deliveries.count == 2)
            let first = page.deliveries[0]
            #expect(
                first.headers == [
                    .init(name: "content-type", value: "application/json"), .init(name: "x-event-id", value: "7"),
                ])
            #expect(
                first.duplicateOf == .init(id: "i0", outcome: nil) && first.handledAt == nil && first.outcome == nil)
            #expect(first.receivedAt == Date(timeIntervalSince1970: 1_795_255_200.25) && first.size == 12)
            #expect(page.deliveries[1].outcome == .other("shelved") && page.deliveries[1].handledAt != nil)
            scripted.answer { _ in ownerOK("{\"data\":[],\"next_cursor\":null}") }
            let empty = try await server.inboundDeliveries(connector: "c1")
            #expect(empty.deliveries.isEmpty && scripted.requests.last?.query == nil)
        }
    }

    @Test func aDeliveryReadsItsSignatureAndAnUnknownOneIsKeptAsNotVerified() async throws {
        let wire: [(String?, InboundSignature?)] = [
            (nil, nil), ("null", nil), ("\"held\"", .held), ("\"failed\"", .failed),
            ("\"quarantined\"", .other("quarantined")),
        ]
        let deliveries = wire.map { signature, _ in
            signature.map {
                inboundJSON.replacingOccurrences(
                    of: "\"outcome\":null}", with: "\"outcome\":null,\"signature\":\($0)}")
            } ?? inboundJSON
        }
        let scripted = ScriptedAuthServer { _ in
            ownerOK("{\"data\":[\(deliveries.joined(separator: ","))],\"next_cursor\":null}")
        }
        try await withOwnerServer(scripted) { server in
            let listed = try await server.inboundDeliveries(connector: "c1", state: .any).deliveries
            #expect(listed.map(\.signature) == wire.map(\.1))
            let marked = try await server.markInboundDeliveriesHandled(
                connector: "c1", ids: ["i1"], outcome: .processed)
            #expect(marked.map(\.signature) == wire.map(\.1))
        }
    }

    @Test func aBodyComesBackExactlyAndMarkingHandledSendsTheOutcome() async throws {
        let body = Data([0, 1, 2, 255, 10])
        let scripted = ScriptedAuthServer { request in
            request.method == "GET"
                ? .raw(200, body, headers: ownerContract.merging(["Content-Type": "application/octet-stream"]) { $1 })
                : ownerOK("{\"data\":[\(inboundJSON)]}")
        }
        try await withOwnerServer(scripted) { server in
            #expect(try await server.inboundDeliveryBody(connector: "c1", delivery: "i1") == body)
            #expect(scripted.requests[0].path == "/connectors/c1/deliveries/i1/body")
            let marked = try await server.markInboundDeliveriesHandled(
                connector: "c1", ids: ["i1"], outcome: .processed, expecting: ownerInstance)
            #expect(marked.map(\.id) == ["i1"] && scripted.requests[1].path == "/connectors/c1/deliveries/handled")
            #expect(scripted.requests[1].json as NSDictionary == ["ids": ["i1"], "outcome": "processed"])
            for ids in [[], (0..<201).map(String.init)] {
                let refusal = await ownerFailure {
                    try await server.markInboundDeliveriesHandled(connector: "c1", ids: ids, outcome: .rejected)
                }
                if case .invalid? = refusal {} else { Issue.record("a batch the server refuses was sent") }
            }
            #expect(scripted.requests.count == 2)
            scripted.answer { _ in ownerRefused(404, "delivery_not_found") }
            #expect(
                await ownerFailure { try await server.inboundDeliveryBody(connector: "c1", delivery: "x") }?
                    .ownerRefusal
                    == .deliveryNotFound)
        }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct OwnerAccessReviewTests {
    @Test func aCreatedEdgeTypeIsNewEvenWhenTheSignInWasRenewedFirst() async throws {
        let scripted = ScriptedAuthServer { request in
            switch (request.path, request.headers["Authorization"]) {
            case ("/oauth/token", _):
                .json(200, ["access_token": "at-2", "refresh_token": "rt-2", "token_type": "Bearer"])
            case (_, "Bearer at-2"): ownerOK(edgeTypeJSON, status: 201)
            default: ownerRefused(401, "unauthorized")
            }
        }
        try await withOwnerServer(scripted) { server in
            let made = try await server.register(
                edgeType: NewEdgeType(id: "app.acme.cites", cardinality: .manyToMany))
            #expect(made.isNew)
            #expect(scripted.requests(to: "/edge-types").count == 2)
        }
    }

    @Test func aWebhookCapIsTypedWithItsCapAndRedeliveryReasonsStayApart() async throws {
        let scripted = ScriptedAuthServer { _ in
            ownerRefused(409, "conflict", details: ["reason": "webhook_cap", "cap": 100])
        }
        try await withOwnerServer(scripted) { server in
            let url = URL(string: "https://hooks.example/in")!
            #expect(
                await ownerFailure { try await server.createWebhook(url: url, events: [.itemCreated]) }?.ownerRefusal
                    == .webhookCap(cap: 100))
            scripted.answer { _ in ownerRefused(409, "conflict", details: ["reason": "webhook_cap"]) }
            #expect(
                await ownerFailure { try await server.createWebhook(url: url, events: [.itemCreated]) }?.ownerRefusal
                    == .webhookCap(cap: nil))
            scripted.answer { _ in ownerRefused(409, "conflict", details: ["reason": "delivery_expired"]) }
            #expect(
                await ownerFailure { try await server.createWebhook(url: url, events: [.itemCreated]) }?.ownerRefusal
                    == .redeliveryRefused(reason: .deliveryExpired))
            scripted.answer { _ in ownerRefused(409, "conflict") }
            #expect(
                await ownerFailure { try await server.createWebhook(url: url, events: [.itemCreated]) }?.ownerRefusal
                    == .changedDuringCall)
        }
    }

    @Test func listsThatTakeNoCursorRefuseAPageTheyCannotAsk() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK("{\"data\":[],\"next_cursor\":\"more\"}") }
        try await withOwnerServer(scripted) { server in
            for (name, call) in [
                ("sign-ins", { _ = try await server.signIns() } as () async throws -> Void),
                ("passkeys", { _ = try await server.ownerPasskeys() }),
                ("keys", { _ = try await server.apiKeys() }),
                ("grants", { _ = try await server.appGrants() }),
                ("webhooks", { _ = try await server.webhooks() }),
            ] {
                do {
                    try await call()
                    Issue.record("\(name) answered a short list for a page it cannot ask for")
                } catch let error as MarfaError {
                    if case .decoding = error {} else { Issue.record("\(name) threw \(error)") }
                }
            }
            scripted.answer { _ in ownerOK("{\"data\":[],\"next_cursor\":null}") }
            let keys = try await server.apiKeys()
            let hooks = try await server.webhooks()
            #expect(keys.isEmpty && hooks.isEmpty)
        }
    }

    @Test func anEndpointPathNeverPrints() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK(endpointJSON, status: 201) }
        try await withOwnerServer(scripted) { server in
            let made = try await server.createInboundEndpoint(connector: "c1")
            #expect(made.path == "/hooks/c1/abc")
            var dumped = ""
            dump(made, to: &dumped)
            for text in [String(describing: made), String(reflecting: made), "\(made)", dumped] {
                #expect(!text.contains("abc") && !text.contains("/hooks"))
            }
            #expect(String(describing: made).contains("e1"))
        }
    }
}
