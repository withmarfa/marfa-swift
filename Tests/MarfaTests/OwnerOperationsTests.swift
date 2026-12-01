import Foundation
import Synchronization
import Testing

@testable import Marfa
@testable import MarfaAPI
@testable import MarfaTypes

private let service = "com.withmarfa.marfa-swift.tests"
private let contract = ["X-Marfa-Contract": String(marfaContractVersion)]
private let jsonHeaders = contract.merging(["Content-Type": "application/json"]) { $1 }
private let client = Authorization.Client(
    name: "Owner tests", redirect: URL(string: "so.marfa.tests:/signed-in"), scopes: ["core.note:read"],
    permissions: [.backupsManage, .configManage])

private let tags: ScriptedAuthServer.Reply = .raw(
    200, Data(#"{"data": [{"tag": "reading", "count": 2}], "next_cursor": null}"#.utf8), headers: jsonHeaders)

private let challenge: ScriptedAuthServer.Reply = .json(
    401, ["error": ["code": "insufficient_user_authentication", "message": "sign in again"]],
    headers: contract.merging([
        "WWW-Authenticate": #"Bearer error="insufficient_user_authentication", max_age="300""#
    ]) { $1 })

private func refused(_ status: Int, _ code: String, details: [String: any Sendable]? = nil)
    -> ScriptedAuthServer.Reply
{
    var error: [String: any Sendable] = ["code": code, "message": "scripted \(code)"]
    if let details { error["details"] = details }
    return .json(status, ["error": error], headers: contract)
}

private func tokens(_ access: String) -> ScriptedAuthServer.Reply {
    .json(
        200,
        [
            "access_token": access, "refresh_token": "rt-\(access)", "token_type": "Bearer", "expires_in": 3600,
            "scope": "core.note:read backups.manage config.manage offline_access",
        ])
}

/// Answers discovery, registration and the token endpoint, and hands the rest to `rest`.
private func marfa(
    _ server: ScriptedAuthServer, _ rest: @escaping @Sendable (ScriptedAuthServer.Request) -> ScriptedAuthServer.Reply
) {
    let discovery = server.discovery()
    server.answer { request in
        switch request.path {
        case "/.well-known/oauth-authorization-server": discovery
        case "/oauth/register": .json(201, ["client_id": "client-1"])
        case "/oauth/token": tokens("at-2")
        case "/oauth/revoke": .json(200, [:])
        default: rest(request)
        }
    }
}

/// A browser that records the address it was sent to and approves at once, or does what `then` says.
private final class Sheet: Sendable {
    private let shown = Mutex<[URL]>([])
    var urls: [URL] { shown.withLock { $0 } }
    var count: Int { urls.count }

    func maxAge(_ index: Int = 0) -> String? {
        URLComponents(url: urls[index], resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "max_age" }?
            .value
    }

    func approve(cancel: Bool = false) -> @MainActor @Sendable (URL, String) async throws -> URL {
        { [self] url, _ in
            shown.withLock { $0.append(url) }
            if cancel { throw SignInError.canceled }
            let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first {
                $0.name == "state"
            }?.value
            return URL(string: "so.marfa.tests:/signed-in?code=the-code&state=\(state ?? "")")!
        }
    }
}

private func signedIn(_ scripted: ScriptedAuthServer, _ keychain: Keychain, _ sheet: Sheet?, cancel: Bool = false)
    throws -> Server
{
    let authorization = try Authorization(
        server: scripted.url, client: client, keychain: keychain, service: service, transport: scripted.transport())
    try authorization.place.keep(
        KeptSignIn(
            clientId: "client-1", grantTypes: ["authorization_code", "refresh_token"],
            redirect: client.redirect?.absoluteString, accessToken: "at-1", refreshToken: "rt-1",
            scope: "core.note:read backups.manage config.manage offline_access",
            tokenEndpoint: "\(scripted.origin)/oauth/token", revocationEndpoint: "\(scripted.origin)/oauth/revoke"))
    let server = try Server(url: scripted.url, credential: #require(try authorization.credential()))
    guard let sheet else { return server }
    return server.confirming(sheet.approve(cancel: cancel))
}

private func failure(_ call: () async throws -> some Any) async -> MarfaError? {
    do {
        _ = try await call()
        return nil
    } catch {
        return error as? MarfaError
    }
}

@Suite(.timeLimit(.minutes(1)))
struct OwnerOperationsTests {
    @Test func aChallengeSignsTheOwnerInAgainWithTheMaxAgeAndTheCallGoesOnceMore() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            marfa(scripted) { $0.headers["Authorization"] == "Bearer at-2" ? tags : challenge }
            let sheet = Sheet()
            let api = Client(try signedIn(scripted, keychain, sheet), through: nil, timeout: .seconds(30))
            let page = try await api.listTags().ok.body.json
            #expect(page.data.map(\.tag) == ["reading"])
            #expect(sheet.count == 1 && sheet.maxAge() == "300")
            #expect(
                scripted.requests(to: "/tags").map { $0.headers["Authorization"] } == ["Bearer at-1", "Bearer at-2"])
            let authorize = try #require(sheet.urls.first)
            #expect(authorize.absoluteString.contains("scope=core.note:read%20backups.manage"))
        }
    }

    @Test func theNewSignInIsKeptForTheNextCall() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            marfa(scripted) { $0.headers["Authorization"] == "Bearer at-2" ? tags : challenge }
            let server = try signedIn(scripted, keychain, Sheet())
            _ = try await Client(server, through: nil, timeout: .seconds(30)).listTags()
            #expect(try server.credential?.accessToken() == "at-2")
        }
    }

    @Test func aSecondChallengeIsAnErrorAndStartsNoSecondSheet() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            marfa(scripted) { _ in challenge }
            let sheet = Sheet()
            let api = Client(try signedIn(scripted, keychain, sheet), through: nil, timeout: .seconds(30))
            let error = await failure { try await api.listTags() }
            guard case .confirmationRequired(let maxAge, _, _)? = error else {
                Issue.record("expected confirmationRequired, got \(String(describing: error))")
                return
            }
            #expect(maxAge == 300)
            #expect(sheet.count == 1)
            #expect(scripted.requests(to: "/tags").count == 2)
        }
    }

    @Test func aCanceledSheetIsCanceledAndTheCallIsNotSentAgain() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            marfa(scripted) { _ in challenge }
            let api = Client(
                try signedIn(scripted, keychain, Sheet(), cancel: true), through: nil, timeout: .seconds(30))
            let error = await failure { try await api.listTags() }
            #expect(error?.code() == "canceled", "\(String(describing: error))")
            #expect(scripted.requests(to: "/tags").count == 1)
            #expect(scripted.requests(to: "/oauth/token").isEmpty)
        }
    }

    @Test func aSignInKeptOnAnotherClientDuringTheSheetLeavesTheChallengeAsTheErrorAndTheCallUnsent() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            marfa(scripted) { $0.headers["Authorization"] == "Bearer at-2" ? tags : challenge }
            let authorization = try Authorization(
                server: scripted.url, client: client, keychain: keychain, service: service,
                transport: scripted.transport())
            let sheet = Sheet()
            let server = try signedIn(scripted, keychain, nil).confirming { url, scheme in
                // Another holder sharing the keychain keeps a sign-in on a client of its own meanwhile.
                var other = try #require(try authorization.place.read())
                other.clientId = "client-9"
                other.accessToken = "at-9"
                other.refreshToken = "rt-9"
                try authorization.place.keep(other)
                return try await sheet.approve()(url, scheme)
            }
            let error = await failure { try await Client(server, through: nil, timeout: .seconds(30)).listTags() }
            guard case .confirmationRequired(let maxAge, _, _)? = error else {
                Issue.record("expected confirmationRequired, got \(String(describing: error))")
                return
            }
            #expect(maxAge == 300)
            #expect(sheet.count == 1)
            #expect(scripted.requests(to: "/tags").map { $0.headers["Authorization"] } == ["Bearer at-1"])
            #expect(try authorization.place.read()?.clientId == "client-9")
            let revoked = scripted.requests(to: "/oauth/revoke").map(\.form)
            #expect(revoked == [["token": "at-2", "token_type_hint": "access_token", "client_id": "client-1"]])
        }
    }

    @Test func withNoWayToShowTheSheetTheChallengeIsTheError() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            marfa(scripted) { _ in challenge }
            let api = Client(try signedIn(scripted, keychain, nil), through: nil, timeout: .seconds(30))
            let error = await failure { try await api.listTags() }
            #expect(error?.fixedText.type == "confirmation_required", "\(String(describing: error))")
            #expect(scripted.requests(to: "/tags").count == 1)
        }
    }

    @Test func aServerCallConfirmsTheSameWay() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            marfa(scripted) {
                $0.headers["Authorization"] == "Bearer at-2"
                    ? .raw(200, Data(#"{"data": [], "next_cursor": null}"#.utf8), headers: jsonHeaders) : challenge
            }
            let sheet = Sheet()
            let page = try await signedIn(scripted, keychain, sheet).snapshots(ofItem: "i1")
            #expect(page.snapshots.isEmpty && sheet.maxAge() == "300")
        }
    }

    @Test func aPlainRenewalWhileTheCallWaitsStillLeadsToTheSheet() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            let authorization = try Authorization(
                server: scripted.url, client: client, keychain: keychain, service: service,
                transport: scripted.transport())
            let renewed = KeptSignIn(
                clientId: "client-1", grantTypes: ["authorization_code", "refresh_token"],
                redirect: client.redirect?.absoluteString, accessToken: "at-renewed", refreshToken: "rt-renewed",
                scope: "core.note:read backups.manage config.manage offline_access",
                tokenEndpoint: "\(scripted.origin)/oauth/token", revocationEndpoint: "\(scripted.origin)/oauth/revoke")
            marfa(scripted) { request in
                if request.headers["Authorization"] == "Bearer at-2" { return tags }
                // Another call renews the token after this request was sent, which the server keeps challenging.
                try? authorization.place.keep(renewed)
                return challenge
            }
            let sheet = Sheet()
            let api = Client(try signedIn(scripted, keychain, sheet), through: nil, timeout: .seconds(30))
            let page = try await api.listTags().ok.body.json
            #expect(page.data.map(\.tag) == ["reading"])
            #expect(sheet.count == 1 && sheet.maxAge() == "300")
            #expect(
                scripted.requests(to: "/tags").map { $0.headers["Authorization"] } == ["Bearer at-1", "Bearer at-2"])
        }
    }

    @Test func aSignInAnotherCallConfirmedLetsAWaitingCallGoOnWithoutASheet() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            marfa(scripted) { $0.headers["Authorization"] == "Bearer at-2" ? tags : challenge }
            let sheet = Sheet()
            let server = try signedIn(scripted, keychain, sheet)
            let waiting = server.confirmationMark()
            _ = try await Client(server, through: nil, timeout: .seconds(30)).listTags()
            #expect(sheet.count == 1)
            let token = try await server.confirmedToken(
                since: waiting, challenge: .confirmationRequired(maxAgeSeconds: 300, message: "", server: nil))
            #expect(token == "at-2" && sheet.count == 1)
            let later = try await server.confirmedToken(
                since: server.confirmationMark(),
                challenge: .confirmationRequired(maxAgeSeconds: 300, message: "", server: nil))
            #expect(later == "at-2" && sheet.count == 2)
        }
    }

    @Test func callsWaitingOnTheSameChallengeShareOneSheet() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            marfa(scripted) { $0.headers["Authorization"] == "Bearer at-2" ? tags : challenge }
            let sheet = Sheet()
            let api = Client(try signedIn(scripted, keychain, sheet), through: nil, timeout: .seconds(30))
            async let first = api.listTags()
            async let second = api.listTags()
            _ = try await (first, second)
            #expect(sheet.count == 1)
        }
    }

    @Test func aKeyIsRefusedWithItsOwnErrorAndFixedText() async throws {
        let scripted = ScriptedAuthServer { _ in refused(403, "app_sign_in_required") }
        let api = Client(
            try Server(url: scripted.url, key: "marfa_k1_test"), through: scripted.transport().session,
            timeout: .seconds(30))
        let error = await failure { try await api.listTags() }
        guard case .appSignInRequired(let message, _)? = error else {
            Issue.record("expected appSignInRequired, got \(String(describing: error))")
            return
        }
        #expect(message.contains("an app you signed in to"))
        #expect(!message.contains("scripted"))
        #expect(error?.fixedText.type == "app_sign_in_required" && error?.fixedText.code == "app_sign_in_required")
        #expect(scripted.requests.count == 1)
    }

    @Test func aSecretSettingIsWrittenAndReadBackOnlyAsSet() async throws {
        let scripted = ScriptedAuthServer { request in
            let answer = #"{"instance_id": "inst", "secrets_set": ["object_store_secret_access_key"]}"#
            return request.method == "GET" || request.method == "PATCH"
                ? .raw(200, Data(answer.utf8), headers: jsonHeaders) : .json(404, [:])
        }
        let api = Client(
            try Server(url: scripted.url, key: "marfa_k1_test"), through: scripted.transport().session,
            timeout: .seconds(30))
        let stored = try await api.updateConfig(
            body: .json(.init(objectStoreSecretAccessKey: .value("hunter2")))
        ).ok.body.json
        let sent = try #require(scripted.requests(to: "/config").first)
        #expect(sent.json["object_store_secret_access_key"] as? String == "hunter2")
        #expect(stored.secretsSet == ["object_store_secret_access_key"])
        let read = try await api.getConfig().ok.body.json
        #expect(read.secretsSet == ["object_store_secret_access_key"])
        let text = String(decoding: try JSONEncoder().encode(read), as: UTF8.self)
        #expect(!text.contains("hunter2"))
    }

    @Test func anUpdateTheServerCannotMakeKeepsItsCodeAndTheStepToDoOnTheHost() async throws {
        for code in ["update_unavailable", "update_not_ready"] {
            let scripted = ScriptedAuthServer { _ in
                refused(409, code, details: ["step": "Run the installer on the host."])
            }
            let api = Client(
                try Server(url: scripted.url, key: "marfa_k1_test"), through: scripted.transport().session,
                timeout: .seconds(30))
            let error = await failure { try await api.startUpdate() }
            guard case .server(let status, let got, _, let details, _)? = error else {
                Issue.record("expected server, got \(String(describing: error))")
                return
            }
            #expect(status == 409 && got == code)
            #expect(details == .object(["step": .string("Run the installer on the host.")]))
        }
    }

    @Test func movingTheSignInAddressIsCheckedThenConfirmedForTheOwner() async throws {
        let scripted = ScriptedAuthServer { request in
            if request.path == "/config/address-check" {
                return .raw(
                    200,
                    Data(
                        """
                        {"sign_in_address": "https://new.example", "addresses": ["https://new.example"],
                         "requires_confirmation": true, "consequences": [], "next_steps": [
                         {"code": "sign_in", "sentence": "Sign in.", "url": "https://new.example/auth/sign-in"}]}
                        """.utf8), headers: jsonHeaders)
            }
            return .raw(200, Data(#"{"instance_id": "inst"}"#.utf8), headers: jsonHeaders)
        }
        let api = Client(
            try Server(url: scripted.url, key: "marfa_k1_test"), through: scripted.transport().session,
            timeout: .seconds(30))
        let change = AddressChange(signInAddress: .set("https://new.example"), addresses: .clear)
        let check = try await api.check(change)
        #expect(check.answer.requiresConfirmation && check.answer.nextSteps.map(\.code) == [.signIn])
        #expect(check.change == change)
        let checkSent = try #require(scripted.requests(to: "/config/address-check").first)
        #expect(checkSent.json["sign_in_address"] as? String == "https://new.example")
        #expect(checkSent.json["addresses"] is NSNull)
        #expect(checkSent.json["confirm_sign_in_address_change"] == nil)
        _ = try await api.apply(check, expecting: "inst")
        let sent = try #require(scripted.requests(to: "/config").first)
        #expect(sent.method == "PATCH" && sent.headers["X-Marfa-Instance-Id"] == "inst")
        #expect(sent.json["confirm_sign_in_address_change"] as? Bool == true)
        #expect(sent.json["sign_in_address"] as? String == "https://new.example")
    }

    @Test func aChangeThatNeedsNoConfirmationIsNotConfirmed() async throws {
        let scripted = ScriptedAuthServer { _ in
            .raw(200, Data(#"{"instance_id": "inst"}"#.utf8), headers: jsonHeaders)
        }
        let api = Client(
            try Server(url: scripted.url, key: "marfa_k1_test"), through: scripted.transport().session,
            timeout: .seconds(30))
        let answer = try JSONDecoder().decode(
            Components.Schemas.AddressCheck.self,
            from: Data(
                #"{"sign_in_address": "https://a.example", "addresses": [], "requires_confirmation": false, "consequences": [], "next_steps": []}"#
                    .utf8))
        let check = AddressChangeCheck(change: AddressChange(addresses: .set(["https://a.example"])), answer: answer)
        _ = try await api.apply(check)
        let sent = try #require(scripted.requests(to: "/config").first)
        #expect(sent.json["confirm_sign_in_address_change"] == nil)
    }

    @Test func theChallengeNamesItsMaxAge() {
        #expect(maxAge(#"Bearer error="insufficient_user_authentication", max_age="300""#) == 300)
        #expect(maxAge(#"Bearer error="x", max_age=0"#) == 0)
        #expect(maxAge("Bearer") == nil)
        #expect(maxAge(nil) == nil)
    }

    @Test func permissionsAreAskedForByNameAndCheckedOnTheCredential() async throws {
        #expect(client.scopes == ["core.note:read", "backups.manage", "config.manage"])
        let named = Set(InstancePermission.allCases.map(\.rawValue))
        // An app cannot ask for `connectors.host`: only a connector host's own key holds it.
        #expect(named == Set(Components.Schemas.Permission.allCases.map(\.rawValue)).subtracting(["connectors.host"]))
        #expect(named.count == 14 && !named.contains("profile.username:write"))
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            let credential = try #require(try signedIn(scripted, keychain, nil).credential)
            #expect(credential.grants(.backupsManage) && !credential.grants(.keysManage))
        }
    }

    @Test func applyingSendsExactlyWhatWasChecked() async throws {
        let scripted = ScriptedAuthServer { request in
            if request.path == "/config/address-check" {
                return .raw(
                    200,
                    Data(
                        #"{"sign_in_address": "https://checked.example", "addresses": ["https://checked.example"], "requires_confirmation": true, "consequences": [], "next_steps": []}"#
                            .utf8), headers: jsonHeaders)
            }
            return .raw(200, Data(#"{"instance_id": "inst"}"#.utf8), headers: jsonHeaders)
        }
        let api = Client(
            try Server(url: scripted.url, key: "marfa_k1_test"), through: scripted.transport().session,
            timeout: .seconds(30))
        var change = AddressChange(signInAddress: .set("https://checked.example"))
        let check = try await api.check(change)
        change.signInAddress = .set("https://other.example")
        change.addresses = .set(["https://other.example"])
        _ = try await api.apply(check)
        let sent = try #require(scripted.requests(to: "/config").first)
        #expect(sent.json["sign_in_address"] as? String == "https://checked.example")
        #expect(sent.json["addresses"] == nil)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ConfirmingBeforeAWrite {
    @Test func theOwnerSignsInAgainAndNoCallIsSent() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            marfa(scripted) { $0.headers["Authorization"] == "Bearer at-2" ? tags : challenge }
            let sheet = Sheet()
            let server = try signedIn(scripted, keychain, sheet)
            try await server.confirmSignIn()

            #expect(sheet.count == 1 && sheet.maxAge() == "0")
            #expect(try server.credential?.accessToken() == "at-2")
            #expect(scripted.requests(to: "/tags").isEmpty)
            _ = try await Client(server, through: nil, timeout: .seconds(30)).listTags()
            #expect(scripted.requests(to: "/tags").map { $0.headers["Authorization"] } == ["Bearer at-2"])
            #expect(sheet.count == 1)
        }
    }

    @Test func theAgeAskedForIsTheOneSent() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            marfa(scripted) { _ in tags }
            let sheet = Sheet()
            try await signedIn(scripted, keychain, sheet).confirmSignIn(maxAgeSeconds: 600)
            #expect(sheet.maxAge() == "600")
        }
    }

    /// Only a sign-in the owner was asked for just now stands in for a challenged call's own sheet.
    @Test(arguments: [(UInt64(0), 1), (600, 2)])
    func aCallChallengedMeanwhileGoesOnWithoutASheetOnlyAfterANewSignIn(maxAge: UInt64, sheets: Int) async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            marfa(scripted) { _ in tags }
            let sheet = Sheet()
            let server = try signedIn(scripted, keychain, sheet)
            let sent = server.confirmationMark()
            try await server.confirmSignIn(maxAgeSeconds: maxAge)
            _ = try await server.confirmedToken(
                since: sent, challenge: .confirmationRequired(maxAgeSeconds: 900, message: "", server: nil))
            #expect(sheet.count == sheets)
        }
    }

    @Test func aClosedSheetIsCanceledAndTheSignInIsAsItWas() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            marfa(scripted) { _ in tags }
            let server = try signedIn(scripted, keychain, Sheet(), cancel: true)
            let error = await failure { try await server.confirmSignIn() }
            #expect(error?.code() == "canceled", "\(String(describing: error))")
            #expect(try server.credential?.accessToken() == "at-1")
        }
    }

    @Test func aKeyAndAServerNotSetUpToConfirmAreRefusedWithNoRequest() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            marfa(scripted) { _ in tags }
            let key = try Server(url: scripted.url, key: "marfa_k1_test").confirming(Sheet().approve())
            let keyError = await failure { try await key.confirmSignIn() }
            #expect(keyError?.fixedText.type == "app_sign_in_required", "\(String(describing: keyError))")
            let plain = try signedIn(scripted, keychain, nil)
            let plainError = await failure { try await plain.confirmSignIn() }
            guard case .invalid? = plainError else {
                Issue.record("expected invalid, got \(String(describing: plainError))")
                return
            }
            #expect(scripted.requests.isEmpty)
        }
    }

    @Test func aDeviceSignInHasNoBrowserToConfirmWith() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer()
            marfa(scripted) { _ in tags }
            let server = try signedIn(scripted, keychain, Sheet())
            let authorization = try Authorization(
                server: scripted.url, client: client, keychain: keychain, service: service,
                transport: scripted.transport())
            var kept = try #require(try authorization.place.read())
            kept.redirect = nil
            try authorization.place.keep(kept)
            let error = await failure { try await server.confirmSignIn() }
            #expect(error?.fixedText.type == "confirmation_required", "\(String(describing: error))")
        }
    }
}
