import Foundation
import MarfaAPI
import Synchronization
import Testing

@testable import Marfa

@Suite(
    .serialized,
    .enabled(if: OwnServer.monorepo != nil, "set MARFA_MONOREPO to a marfa checkout whose server is built"),
    .timeLimit(.minutes(5)))
struct LiveSignIn {
    static let service = "com.withmarfa.marfa-swift.tests"

    @Test func aDeviceSignInWritesRenewsAndEndsWhenTheGrantIsRevoked() async throws {
        let own = try await OwnServer.boot()
        do {
            try await inIsolatedKeychainAsync { keychain, _ async throws in
                try await Self.run(own, keychain)
            }
        } catch {
            try await own.end()
            throw error
        }
        try await own.end()
    }

    @Test func signingInAgainLeavesOneGrantAndTheNewSignInWorks() async throws {
        let own = try await OwnServer.boot()
        do {
            try await inIsolatedKeychainAsync { keychain, _ async throws in
                try await Self.signInAgain(own, keychain)
            }
        } catch {
            try await own.end()
            throw error
        }
        try await own.end()
    }

    @Test func widenAnAppsAccessKeepsItsGrantAndTheWebhooksItMadeUntilItSignsOut() async throws {
        let own = try await OwnServer.boot()
        do {
            try await inIsolatedKeychainAsync { keychain, _ async throws in
                try await Self.widen(own, keychain)
            }
        } catch {
            try await own.end()
            throw error
        }
        try await own.end()
    }

    private static func widen(_ own: OwnServer, _ keychain: Keychain) async throws {
        let redirect = URL(string: "com.withmarfa.marfa-swift.tests:/signed-in")
        let first = try Authorization(
            server: own.url,
            client: Authorization.Client(
                name: "marfa-swift live tests", redirect: redirect, scopes: ["core.note:read"],
                permissions: [.webhooksManage]),
            keychain: keychain, service: service)
        let credential = try await first.signIn(browser: browserApproval(on: own))
        #expect(credential.grants(.webhooksManage))
        let kept = try #require(try first.place.read())
        let made = try await Client(Server(url: own.url, credential: credential)).createWebhook(
            body: .json(.init(url: "https://example.com/marfa-swift-live-hook", events: [.item_created])))
        let webhook = try made.created.body.json.id
        #expect(try await webhooks(own) == [[webhook, kept.clientId]])
        let grant = try await grantIDs(own)
        #expect(grant.map { $0[1] } == [kept.clientId])

        let widening = try Authorization(
            server: own.url,
            client: Authorization.Client(
                name: "marfa-swift live tests", redirect: redirect, scopes: ["core.note:read"],
                permissions: [.webhooksManage, .instanceRead]),
            keychain: keychain, service: service)
        let widened = try await widening.signIn(browser: browserApproval(on: own))
        #expect(!widened.replacedGrantStands)
        #expect(widened.grants(.instanceRead))
        #expect(try widening.place.read()?.clientId == kept.clientId)
        #expect(try await grantIDs(own) == grant)
        #expect(try await webhooks(own) == [[webhook, kept.clientId]])
        #expect(try await itemsStatus(kept.accessToken, own) == 401)
        #expect(try await itemsStatus(try #require(try widening.place.read()).accessToken, own) == 200)

        #expect(try await widening.signOut() == .endedAtServer)
        #expect(try await grantIDs(own).isEmpty)
        #expect(try await webhooks(own).isEmpty)
    }

    @Test func signingInToAServerReplacedAtTheSameAddressCompletesOnANewClientThroughEitherFlow() async throws {
        let current = Mutex(try await OwnServer.boot())
        do {
            try await inIsolatedKeychainAsync { keychain, _ async throws in
                var own = current.withLock { $0 }
                let authorization = try Self.authorization(own, keychain, service: Self.service)
                _ = try await authorization.signIn(browser: Self.browserApproval(on: own))
                let browser = try #require(try authorization.place.read())

                own = try await own.replaced()
                current.withLock { [own] in $0 = own }
                let credential = try await authorization.signIn(browser: Self.browserApproval(on: own))
                let again = try #require(try authorization.place.read())
                #expect(again.clientId != browser.clientId)
                #expect(try await Self.grants(own) == [again.clientId])
                #expect(try await Self.itemsStatus(again.accessToken, own) == 200)
                #expect(!credential.replacedGrantStands)

                _ = try await Self.deviceSignIn(authorization, own)
                let device = try #require(try authorization.place.read())
                own = try await own.replaced()
                current.withLock { [own] in $0 = own }
                let replaced = try await Self.deviceSignIn(authorization, own)
                let last = try #require(try authorization.place.read())
                #expect(last.clientId != device.clientId)
                #expect(try await Self.grants(own) == [last.clientId])
                #expect(try await Self.itemsStatus(last.accessToken, own) == 200)
                #expect(!replaced.replacedGrantStands)
            }
        } catch {
            try? await current.withLock { $0 }.end()
            throw error
        }
        try await current.withLock { $0 }.end()
    }

    private static func signInAgain(_ own: OwnServer, _ keychain: Keychain) async throws {
        let authorization = try Authorization(
            server: own.url,
            client: Authorization.Client(
                name: "marfa-swift live tests", redirect: URL(string: "com.withmarfa.marfa-swift.tests:/signed-in"),
                scopes: ["core.note:read"]),
            keychain: keychain, service: service)

        _ = try await authorization.signIn(browser: browserApproval(on: own))
        let browser = try #require(try authorization.place.read())
        #expect(try await grants(own) == [browser.clientId])
        let started = try await authorization.startDeviceSignIn()
        try await approve(started.userCode, on: own)
        #expect(try await started.credential().replacedGrantStands == false)
        let device = try #require(try authorization.place.read())
        #expect(device.clientId != browser.clientId)
        #expect(try await grants(own) == [device.clientId])
        #expect(try await itemsStatus(browser.accessToken, own) == 401)
        #expect(try await itemsStatus(device.accessToken, own) == 200)

        let grant = try await grantIDs(own)
        let again = try await authorization.startDeviceSignIn()
        try await approve(again.userCode, on: own)
        #expect(try await again.credential().replacedGrantStands == false)
        let second = try #require(try authorization.place.read())
        #expect(second.clientId == device.clientId)
        #expect(try await grantIDs(own) == grant)
        #expect(try await itemsStatus(device.accessToken, own) == 401)
        #expect(try await itemsStatus(second.accessToken, own) == 200)
        let renewal = try formRequest(
            device.tokenEndpoint,
            [
                ("grant_type", "refresh_token"), ("refresh_token", try #require(second.refreshToken)),
                ("client_id", second.clientId),
            ])
        let (_, renewed) = try await URLSession.shared.data(for: renewal)
        #expect((renewed as? HTTPURLResponse)?.statusCode == 200)
    }

    private static func grants(_ own: OwnServer) async throws -> [String] {
        try await listed("grants", own).compactMap { $0["client_id"] as? String }
    }

    private static func grantIDs(_ own: OwnServer) async throws -> [[String]] {
        try await listed("grants", own).map { [$0["id"] as? String ?? "", $0["client_id"] as? String ?? ""] }
    }

    private static func webhooks(_ own: OwnServer) async throws -> [[String]] {
        try await listed("webhooks", own).map {
            [$0["id"] as? String ?? "", ($0["maker"] as? [String: Any])?["id"] as? String ?? ""]
        }
    }

    private static func listed(_ path: String, _ own: OwnServer) async throws -> [[String: Any]] {
        var request = URLRequest(url: own.url.appending(path: path))
        request.setValue("Bearer \(own.key)", forHTTPHeaderField: "Authorization")
        let (body, response) = try await URLSession.shared.data(for: request)
        try #require((response as? HTTPURLResponse)?.statusCode == 200, "the \(path) could not be listed")
        let listed = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        return listed["data"] as? [[String: Any]] ?? []
    }

    private static func itemsStatus(_ accessToken: String, _ own: OwnServer) async throws -> Int {
        var request = URLRequest(
            url: own.url.appending(path: "items").appending(queryItems: [.init(name: "limit", value: "1")]))
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (_, response) = try await URLSession.shared.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    static func browserApproval(
        on own: OwnServer, turningDown refused: [String] = []
    ) -> @MainActor @Sendable (URL, String) async throws -> URL {
        { authorize, scheme in
            let origin = own.url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let cookie = try await ownerCookie(own, session)
            var asked = URLRequest(url: authorize)
            asked.setValue(cookie, forHTTPHeaderField: "Cookie")
            var landed = try await sentTo(asked, session, own)
            if landed.scheme != scheme {
                var page = URLRequest(url: landed)
                page.setValue(cookie, forHTTPHeaderField: "Cookie")
                let (html, shown) = try await session.data(for: page, delegate: NoRedirect())
                try #require((shown as? HTTPURLResponse)?.statusCode == 200, "the consent screen was refused")
                var form = URLComponents()
                form.queryItems =
                    [
                        URLQueryItem(name: "decision", value: "approve"),
                        URLQueryItem(name: "authorization_request", value: landed.query()),
                    ] + asDrawn(String(decoding: html, as: UTF8.self)).filter { !refused.contains($0.value ?? "") }
                var decision = URLRequest(url: try #require(URL(string: "\(origin)/auth/consent")))
                decision.httpMethod = "POST"
                decision.setValue(cookie, forHTTPHeaderField: "Cookie")
                decision.setValue(origin, forHTTPHeaderField: "Origin")
                decision.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                decision.httpBody = Data(
                    (form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
                landed = try await sentTo(decision, session, own)
            }
            try #require(landed.scheme == scheme, "the approval sent the browser to \(landed)")
            return landed
        }
    }

    private static func sentTo(_ request: URLRequest, _ session: URLSession, _ own: OwnServer) async throws -> URL {
        let (body, response) = try await session.data(for: request, delegate: NoRedirect())
        let http = try #require(response as? HTTPURLResponse)
        let location =
            http.value(forHTTPHeaderField: "Location")
            ?? ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["url"] as? String
        return try #require(location.flatMap { URL(string: $0, relativeTo: own.url)?.absoluteURL })
    }

    private static func run(_ own: OwnServer, _ keychain: Keychain) async throws {
        let authorization = try Authorization(
            server: own.url,
            client: Authorization.Client(
                name: "marfa-swift live tests", scopes: ["core.note:read", "core.note:write"]),
            keychain: keychain, service: service)
        #expect(try authorization.credential() == nil)

        let started = try await authorization.startDeviceSignIn()
        #expect(origin(of: started.verificationURL) == origin(of: own.url))
        try await approve(started.userCode, on: own)
        let credential = try await started.credential()
        #expect(credential.scopes.contains("core.note:write"))
        let signedIn = try #require(try authorization.place.read())
        let firstRefresh = try #require(signedIn.refreshToken)

        let server = try Server(url: own.url, credential: credential)
        let copy = try await WorkingCopy.open(store: temporaryStore(), server: server)
        _ = try await copy.hydrate(types: ["core.note"], tier: .library)
        let before = try await copy.items.create(note("written while the first access token holds"))
        #expect(try await copy.queue.drain().verdicts.map(\.verdict) == [.accepted])
        #expect(try await authorization.place.read()?.accessToken == signedIn.accessToken)

        try await revoke(signedIn.accessToken, hint: "access_token", clientId: signedIn.clientId, own)
        #expect(try await itemsStatus(signedIn.accessToken, own) == 401)
        let after = try await copy.items.create(note("written after the access token expired"))
        #expect(try await copy.queue.drain().verdicts.map(\.verdict) == [.accepted])
        let renewed = try #require(try authorization.place.read())
        #expect(renewed.accessToken != signedIn.accessToken)
        #expect(renewed.refreshToken != firstRefresh)
        #expect(try await read(try #require(after.itemId), own) == 200)
        #expect(try await read(try #require(before.itemId), own) == 200)

        try await revoke(try #require(renewed.refreshToken), hint: "refresh_token", clientId: renewed.clientId, own)
        _ = try await copy.items.create(note("written after the grant ended"))
        await #expect {
            try await copy.queue.drain()
        } throws: { error in
            guard case MarfaError.signedOut = error else { return false }
            return true
        }
        #expect(try authorization.place.read() == nil)
        #expect(throws: SignInError.notSignedIn) { try Server(url: own.url, credential: credential) }
        await copy.close()
    }

    private static func note(_ title: String) -> Draft {
        Draft(type: "core.note", properties: ["title": .string(title), "body": "b", "notes": "n"], tier: .library)
    }

    private static func ownerCookie(_ own: OwnServer, _ session: URLSession) async throws -> String {
        let owner = try #require(own.owner, "the server printed no test owner")
        let origin = own.url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var fields = URLComponents()
        fields.queryItems = [
            URLQueryItem(name: "username", value: owner.username),
            URLQueryItem(name: "password", value: owner.password),
        ]
        var signIn = URLRequest(url: try #require(URL(string: "\(origin)/auth/sign-in")))
        signIn.httpMethod = "POST"
        signIn.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        signIn.setValue(origin, forHTTPHeaderField: "Origin")
        signIn.httpBody = Data(
            (fields.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        let (_, signedIn) = try await session.data(for: signIn, delegate: NoRedirect())
        let response = try #require(signedIn as? HTTPURLResponse)
        let location = response.value(forHTTPHeaderField: "Location") ?? ""
        try #require(
            response.statusCode == 302 && !location.contains("error="),
            "the owner could not sign in: \(response.statusCode) \(location)")
        let cookies = HTTPCookie.cookies(
            withResponseHeaderFields: response.allHeaderFields as? [String: String] ?? [:], for: own.url)
        let cookie = try #require(cookies.first { $0.name == "marfa_session" })
        return "\(cookie.name)=\(cookie.value)"
    }

    private static func approve(_ userCode: String, on own: OwnServer) async throws {
        let origin = own.url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let header = try await ownerCookie(own, session)

        var checked = URLComponents()
        checked.queryItems = [URLQueryItem(name: "user_code", value: userCode)]
        var check = URLRequest(url: try #require(URL(string: "\(origin)/auth/device/check")))
        check.httpMethod = "POST"
        check.setValue(header, forHTTPHeaderField: "Cookie")
        check.setValue(origin, forHTTPHeaderField: "Origin")
        check.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        check.httpBody = Data((checked.percentEncodedQuery ?? "").utf8)
        let (_, confirmed) = try await session.data(for: check, delegate: NoRedirect())
        let sent = (confirmed as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location") ?? ""
        try #require(
            (confirmed as? HTTPURLResponse)?.statusCode == 302
                && URL(string: sent, relativeTo: own.url)?.path() == "/auth/device/consent",
            "the check of the device code was refused: \(sent)")

        var consent = URLComponents(string: "\(origin)/auth/device/consent")!
        consent.queryItems = [URLQueryItem(name: "user_code", value: userCode)]
        var page = URLRequest(url: try #require(consent.url))
        page.setValue(header, forHTTPHeaderField: "Cookie")
        let (html, shown) = try await session.data(for: page, delegate: NoRedirect())
        try #require((shown as? HTTPURLResponse)?.statusCode == 200, "the approval page was refused")

        var form = URLComponents()
        form.queryItems =
            [URLQueryItem(name: "user_code", value: userCode), URLQueryItem(name: "decision", value: "approve")]
            + asDrawn(String(decoding: html, as: UTF8.self))
        var approval = URLRequest(url: try #require(URL(string: "\(origin)/auth/device/consent")))
        approval.httpMethod = "POST"
        approval.setValue(header, forHTTPHeaderField: "Cookie")
        approval.setValue(origin, forHTTPHeaderField: "Origin")
        approval.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        approval.httpBody = Data(
            (form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        let (_, approved) = try await session.data(for: approval, delegate: NoRedirect())
        try #require((approved as? HTTPURLResponse)?.statusCode == 200, "the approval was refused")
    }

    private static func asDrawn(_ html: String) -> [URLQueryItem] {
        let fields: Set = ["held", "scopes", "types", "admin", "powers"]
        var posted: [URLQueryItem] = []
        let control = /<select\b[^>]*>[\s\S]*?<\/select>|<input\b[^>]*>/.ignoresCase()
        for match in html.matches(of: control) {
            let source = String(match.output)
            let opening = source.prefix { $0 != ">" }
            guard let name = opening.firstMatch(of: /name="([^"]*)"/).map({ String($0.output.1) }),
                fields.contains(name), !opening.contains(" disabled")
            else { continue }
            let value: String?
            if source.lowercased().hasPrefix("<select") {
                let options = source.matches(of: /<option\b([^>]*)>/).map { String($0.output.1) }
                let chosen = options.first { $0.contains(" selected") } ?? options.first
                value = chosen?.firstMatch(of: /value="([^"]*)"/).map { String($0.output.1) }
            } else {
                guard opening.contains("type=\"hidden\"") else { continue }
                value = opening.firstMatch(of: /value="([^"]*)"/).map { String($0.output.1) }
            }
            if let value, !value.isEmpty {
                posted.append(URLQueryItem(name: name, value: value.replacingOccurrences(of: "&amp;", with: "&")))
            }
        }
        return posted
    }

    private static func revoke(_ token: String, hint: String, clientId: String, _ own: OwnServer) async throws {
        let request = try formRequest(
            "\(own.url.absoluteString)/oauth/revoke",
            [("token", token), ("token_type_hint", hint), ("client_id", clientId)])
        let (_, response) = try await URLSession.shared.data(for: request)
        try #require((response as? HTTPURLResponse)?.statusCode == 200, "the revocation was refused")
    }

    private static func read(_ id: String, _ own: OwnServer) async throws -> Int {
        var request = URLRequest(url: own.url.appending(path: "items/\(id)"))
        request.setValue("Bearer \(own.key)", forHTTPHeaderField: "Authorization")
        let (_, response) = try await URLSession.shared.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

extension LiveSignIn {
    static func authorization(_ own: OwnServer, _ keychain: Keychain, service: String) throws -> Authorization {
        try Authorization(
            server: own.url,
            client: Authorization.Client(
                name: "marfa-swift live tests", redirect: URL(string: "com.withmarfa.marfa-swift.tests:/signed-in"),
                scopes: ["core.note:read", "core.note:write"]),
            keychain: keychain, service: service)
    }

    static func deviceSignIn(_ authorization: Authorization, _ own: OwnServer) async throws -> Credential {
        let started = try await authorization.startDeviceSignIn()
        try await approve(started.userCode, on: own)
        return try await started.credential()
    }

    static func drained(_ copy: WorkingCopy, _ title: String) async throws {
        _ = try await copy.items.create(Self.note(title))
        #expect(try await copy.queue.drain().verdicts.map(\.verdict) == [.accepted])
    }

    @Test func aCopyWhoseGrantEndedFollowsAgainWithANewSignInGivenToUse() async throws {
        let own = try await OwnServer.boot()
        do {
            try await inIsolatedKeychainAsync { keychain, _ async throws in
                let authorization = try Self.authorization(own, keychain, service: Self.service)
                let first = try await Self.deviceSignIn(authorization, own)
                let copy = try await WorkingCopy.open(
                    store: temporaryStore(), server: try Server(url: own.url, credential: first))
                _ = try await copy.hydrate(types: ["core.note"], tier: .library)
                let updates = Updates(copy.updates())
                try await eventually("following") { updates.connection == .following }
                try await Self.drained(copy, "written before the grant ended")

                let kept = try #require(try authorization.place.read())
                try await Self.revoke(kept.accessToken, hint: "access_token", clientId: kept.clientId, own)
                let refresh = try #require(kept.refreshToken)
                try await Self.revoke(refresh, hint: "refresh_token", clientId: kept.clientId, own)
                let waiting = try await copy.items.create(Self.note("queued while signed out"))
                await #expect {
                    try await copy.queue.drain()
                } throws: { error in
                    guard case MarfaError.signedOut = error else { return false }
                    return true
                }
                try await eventually("the copy shows its key refused") {
                    if case .keyRefused? = updates.connection { true } else { false }
                }

                let left = try authorization.place.read()
                let replacement = try Self.authorization(own, keychain, service: Self.service + ".replacement")
                let second = try await Self.deviceSignIn(replacement, own)
                try await bounded("use") { try await copy.use(try Server(url: own.url, credential: second)) }
                try await eventually("the copy asks to be hydrated") {
                    if case .needsHydration? = updates.connection { true } else { false }
                }
                _ = try await copy.hydrate(types: ["core.note"], tier: .library)
                try await eventually("following again") { updates.connection == .following }
                #expect(try await copy.queue.drain().verdicts.map(\.verdict) == [.accepted])
                #expect(try await Self.read(try #require(waiting.itemId), own) == 200)

                let signedIn = try #require(try replacement.place.read())
                try await Self.revoke(signedIn.accessToken, hint: "access_token", clientId: signedIn.clientId, own)
                try await Self.drained(copy, "written after a renewal under the new sign-in")
                let renewed = try #require(try replacement.place.read())
                #expect(renewed.accessToken != signedIn.accessToken)
                #expect(renewed.refreshToken != signedIn.refreshToken)
                #expect(try authorization.place.read() == left, "the renewal read the sign-in the copy left")
                await copy.close()
            }
        } catch {
            try await own.end()
            throw error
        }
        try await own.end()
    }

    @Test func aCopyMovesFromAKeyToACredentialAndBack() async throws {
        let own = try await OwnServer.boot()
        do {
            try await inIsolatedKeychainAsync { keychain, _ async throws in
                let authorization = try Self.authorization(own, keychain, service: Self.service)
                let copy = try await WorkingCopy.open(store: temporaryStore(), server: own.server)
                _ = try await copy.hydrate(types: ["core.note"], tier: .library)
                try await Self.drained(copy, "written with the key")

                let credential = try await Self.deviceSignIn(authorization, own)
                try await copy.use(try Server(url: own.url, credential: credential))
                _ = try await copy.hydrate(types: ["core.note"], tier: .library)
                try await Self.drained(copy, "written with the sign-in")
                let signedIn = try #require(try authorization.place.read())
                try await Self.revoke(signedIn.accessToken, hint: "access_token", clientId: signedIn.clientId, own)
                try await Self.drained(copy, "written after the sign-in renewed")
                #expect(try authorization.place.read()?.accessToken != signedIn.accessToken)

                let left = try #require(try authorization.place.read())
                try await copy.use(own.server)
                _ = try await copy.hydrate(types: ["core.note"], tier: .library)
                try await Self.drained(copy, "written with the key again")
                #expect(try authorization.place.read()?.accessToken == left.accessToken)
                await copy.close()
            }
        } catch {
            try await own.end()
            throw error
        }
        try await own.end()
    }

    @Test func aCopyRefusesAServerAtAnotherAddressAndChangesNothing() async throws {
        let own = try await OwnServer.boot()
        do {
            let copy = try await WorkingCopy.open(store: temporaryStore(), server: own.server)
            _ = try await copy.hydrate(types: ["core.note"], tier: .library)
            let updates = Updates(copy.updates())
            try await eventually("following") { updates.connection == .following }
            let count = updates.all.count
            let elsewhere = try Server(url: URL(string: "http://127.0.0.1:1")!, key: "other")
            await #expect {
                try await copy.use(elsewhere)
            } throws: { error in
                guard case MarfaError.wrongServer(let expected, let got, _) = error else { return false }
                return expected == origin(of: own.url) && got == "http://127.0.0.1:1"
            }
            #expect(updates.all.count == count, "a refused server changed the copy")
            try await Self.drained(copy, "written after the refusal")
            #expect(updates.connection == .following)
            await copy.close()
        } catch {
            try await own.end()
            throw error
        }
        try await own.end()
    }

    @Test func aConfirmedSignInOfTheSameCredentialReachesAnOpenCopyWithoutUse() async throws {
        let own = try await OwnServer.boot()
        do {
            try await inIsolatedKeychainAsync { keychain, _ async throws in
                let authorization = try Self.authorization(own, keychain, service: Self.service)
                let credential = try await authorization.signIn(browser: Self.browserApproval(on: own))
                let copy = try await WorkingCopy.open(
                    store: temporaryStore(), server: try Server(url: own.url, credential: credential))
                _ = try await copy.hydrate(types: ["core.note"], tier: .library)
                try await Self.drained(copy, "written before the confirmation")
                let before = try #require(try authorization.place.read())

                let confirmed = try await credential.reauthorization().signIn(
                    maxAge: 300, browser: Self.browserApproval(on: own))
                #expect(confirmed == credential)
                let after = try #require(try authorization.place.read())
                try await Self.revoke(before.accessToken, hint: "access_token", clientId: before.clientId, own)
                #expect(try await Self.itemsStatus(before.accessToken, own) == 401)

                try await Self.drained(copy, "written after the confirmation")
                #expect(
                    try authorization.place.read() == after,
                    "the copy renewed again instead of taking the confirmed sign-in")
                await copy.close()
            }
        } catch {
            try await own.end()
            throw error
        }
        try await own.end()
    }
}

extension OwnServer {
    func withRecentSignIn(_ body: (Server) async throws -> Void) async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let authorization = try Authorization(
                server: url,
                client: Authorization.Client(
                    name: "marfa-swift connector host live tests",
                    redirect: URL(string: "com.withmarfa.marfa-swift.tests:/signed-in"), scopes: [],
                    permissions: [.connectorsManage]),
                keychain: keychain, service: LiveSignIn.service)
            let credential = try await authorization.signIn(browser: LiveSignIn.browserApproval(on: self))
            try await body(Server(url: url, credential: credential))
        }
    }
}
