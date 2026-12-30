import Foundation
import MarfaAPI
import Testing

@testable import Marfa

private let pixel = Data(
    base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!

@Suite(
    .serialized,
    .enabled(if: OwnServer.monorepo != nil, "set MARFA_MONOREPO to a marfa checkout whose server is built"),
    .timeLimit(.minutes(5)))
struct LiveOwnerAccess {
    private static func against(_ run: (OwnServer) async throws -> Void) async throws {
        let own = try await OwnServer.boot()
        do {
            try await run(own)
        } catch {
            try await own.end()
            throw error
        }
        try await own.end()
    }

    @Test func theProfileAndItsAvatarAreReadChangedAndRefusedAgainstARealServer() async throws {
        try await Self.against { own in
            try await inIsolatedKeychainAsync { keychain, _ async throws in
                let authorization = try Authorization(
                    server: own.url,
                    client: Authorization.Client(
                        name: "marfa-swift owner profile live tests",
                        redirect: URL(string: "com.withmarfa.marfa-swift.tests:/signed-in"),
                        scopes: [
                            "profile.name:write", "profile.avatar:write", "profile.username:read", "profile.email:read",
                        ]),
                    keychain: keychain, service: "com.withmarfa.marfa-swift.tests")
                let credential = try await authorization.signIn(browser: LiveSignIn.browserApproval(on: own))
                let server = try Server(url: own.url, credential: credential)
                try await Self.profile(server, readOnly: own.server)
                _ = try await authorization.signOut()
            }
        }
    }

    private static func profile(_ server: Server, readOnly: Server) async throws {
        let before = try await server.ownerProfile()
        let renamed = try await server.updateOwnerProfile(name: "Live Owner")
        #expect(renamed.name == "Live Owner" && renamed.username == before.username)
        #expect(try await server.ownerProfile().name == "Live Owner")

        let set = try await server.replaceOwnerAvatar(pixel)
        #expect(set.avatar != nil)
        let avatar = try await server.ownerAvatar()
        #expect(avatar.format == .png && avatar.data == pixel)

        let cleared = try await server.updateOwnerProfile(removingAvatar: true)
        #expect(cleared.avatar == nil)
        let none = await Self.failure { try await server.ownerAvatar() }
        if case .notFound? = none {
        } else {
            Issue.record("an avatar that was removed was read: \(String(describing: none))")
        }

        let big = await Self.failure {
            try await server.replaceOwnerAvatar(pixel + Data(count: AvatarFormat.maximumBytes))
        }
        if case .invalid? = big {} else { Issue.record("an avatar over 2 MiB was sent") }
        let text = await Self.failure { try await server.replaceOwnerAvatar(Data("not an image".utf8)) }
        if case .invalid? = text {} else { Issue.record("a text file was sent as an avatar") }

        let forbidden = await Self.failure { try await readOnly.updateOwnerProfile(name: "Nope") }
        if case .forbidden? = forbidden {} else { Issue.record("a key without the permission wrote the profile") }
    }

    @Test func keysAreMadeListedChangedAndRevokedAndSourcesAndEdgeTypesAreRead() async throws {
        try await Self.against { own in
            let server = own.server
            let part = UUID().uuidString.prefix(8).lowercased()
            let made = try await server.createKey(
                NewAPIKey(label: "Live \(part)", source: "live-\(part)", permissions: [.auditRead]))
            #expect(!made.secret.isEmpty && made.key.label == "Live \(part)")
            let listed = try await server.apiKeys()
            #expect(listed.contains { $0.id == made.key.id })
            #expect(try await server.currentKey().id != made.key.id)

            let taken = await Self.failure {
                try await server.createKey(NewAPIKey(label: "Twin", source: "live-\(part)", permissions: [.auditRead]))
            }
            #expect(taken?.ownerRefusal == .keySourceTaken(source: "live-\(part)"), "\(String(describing: taken))")

            let changed = try await server.update(key: made.key.id, APIKeyChanges(label: "Renamed \(part)"))
            #expect(changed.label == "Renamed \(part)")
            try await server.revoke(key: made.key.id)
            let again = await Self.failure { try await server.revoke(key: made.key.id) }
            #expect(again?.ownerRefusal == .keyNotFound, "\(String(describing: again))")
            #expect(try await !server.apiKeys().contains { $0.id == made.key.id })

            let sources = try await server.sources()
            let first = try #require(sources.first)
            #expect(try await server.source(first.code).code == first.code)

            let edge = "app.live\(part).follows"
            let registered = try await server.register(edgeType: NewEdgeType(id: edge, cardinality: .manyToMany))
            #expect(registered.isNew)
            let repeated = await Self.failure {
                try await server.register(edgeType: NewEdgeType(id: edge, cardinality: .manyToMany))
            }
            if case .server(409, "conflict", _, _, _)? = repeated {
            } else {
                Issue.record("\(String(describing: repeated))")
            }
            let widened = try await server.register(
                edgeType: NewEdgeType(id: edge, label: "Follows", cardinality: .manyToMany, evolveConstraints: true))
            #expect(!widened.isNew && widened.edgeType.label == "Follows")
            #expect(try await server.edgeTypes().contains { $0.id == edge })
            try await server.delete(edgeType: edge)
            let missing = await Self.failure { try await server.delete(edgeType: edge) }
            #expect(missing?.ownerRefusal == .edgeTypeNotFound, "\(String(describing: missing))")
        }
    }

    @Test func signInsPasskeysAndAppsAreReadAndTheirRefusalsAreTyped() async throws {
        try await Self.against { own in
            let server = own.server
            let part = UUID().uuidString.prefix(8).lowercased()
            let made = try await server.createKey(
                NewAPIKey(label: "Sign-in \(part)", source: "live-\(part)", permissions: [.auditRead]))
            let signIns = try await server.signIns()
            let mine = try #require(signIns.first { $0.name == "Sign-in \(part)" })
            #expect(mine.kind == .key)
            let renamed = try await server.rename(signIn: mine.id, to: "Renamed \(part)")
            #expect(renamed.name == "Renamed \(part)")
            try await server.end(signIn: mine.id)
            let gone = await Self.failure { try await server.end(signIn: mine.id) }
            #expect(gone?.ownerRefusal == .signInNotFound, "\(String(describing: gone))")
            #expect(try await server.endSignIns(ofKind: .app).ended.isEmpty)
            _ = made

            _ = try await server.ownerPasskeys()
            let link = try await server.passkeyAddURL()
            #expect(link.scheme == "http" || link.scheme == "https")
            let none = await Self.failure { try await server.rename(passkey: "missing", to: "x") }
            #expect(none?.ownerRefusal == .passkeyNotFound, "\(String(describing: none))")

            _ = try await server.appGrants()
            _ = try await server.appVendors()
            let narrow = await Self.failure { try await server.narrow(grant: "missing", to: [], from: []) }
            #expect(narrow?.ownerRefusal == .grantNotFound, "\(String(describing: narrow))")
            let vendor = await Self.failure { try await server.appData(vendor: "app.missing") }
            #expect(vendor?.ownerRefusal == .appVendorNotFound, "\(String(describing: vendor))")
        }
    }

    @Test func webhooksAreMadeChangedRotatedAndRefusedAPrivateAddress() async throws {
        try await Self.against { own in
            let server = own.server
            let private4 = await Self.failure {
                try await server.createWebhook(url: URL(string: "http://127.0.0.1:9/hook")!, events: [.itemCreated])
            }
            #expect(private4?.ownerRefusal == .privateAddressRefused, "\(String(describing: private4))")

            let made = try await server.createWebhook(
                url: URL(string: "https://hooks.example.com/in")!, events: [.itemCreated, .edgeCreated])
            #expect(made.secret.count >= 32 && made.webhook.isActive && made.webhook.version == 1)
            let id = made.webhook.id
            #expect(try await server.webhooks().contains { $0.id == id })
            let read = try await server.webhook(id: id)
            #expect(read.events == [.itemCreated, .edgeCreated] && read.maker != nil)

            let changed = try await server.updateWebhook(id: id, version: read.version, isActive: false)
            #expect(!changed.isActive && changed.version == read.version + 1)
            let stale = await Self.failure {
                try await server.updateWebhook(id: id, version: read.version, isActive: true)
            }
            #expect(
                stale?.ownerRefusal == .changedSinceRead(currentVersion: changed.version),
                "\(String(describing: stale))")

            let rotated = try await server.replaceWebhookSecret(id: id)
            #expect(rotated.secret != made.secret && rotated.secret.count >= 32)
            let page = try await server.webhookDeliveries(id: id, limit: 5)
            #expect(page.deliveries.isEmpty && page.next == nil)
            let redelivery = await Self.failure { try await server.redeliver(delivery: "missing", ofWebhook: id) }
            #expect(redelivery != nil)

            try await server.deleteWebhook(id: id)
            let gone = await Self.failure { try await server.webhook(id: id) }
            #expect(gone?.ownerRefusal == .webhookNotFound, "\(String(describing: gone))")
        }
    }

    @Test func aConnectorTakesAnInboundRequestAndTheOwnerReadsAndHandlesIt() async throws {
        try await Self.against { own in
            let server = own.server
            let part = UUID().uuidString.prefix(8).lowercased()
            let name = "live-\(part)"
            try await server.install(
                pluginBundle: Data(
                    """
                    {  "name": "\(name)",   "format": 1,
                       "title": "Live inbound",  "description": "A plugin the live test installs.", "mark": "lucide:box",
                       "maker": "Tests", "marfa": "0.0.1", "version": "1.0.0", "edge_types": [ ],
                       "types": [ { "id": "common.live\(part)", "description": "A thing.", "fields": { "title": { "type": "string" } } } ],
                       "connector": { "source": "\(name)", "source_name": "Live", "runs": { "on": "host" },
                                      "kinds": [ { "name": "thing", "type": "common.live\(part)", "direction": "in" } ] }
                    }
                    """.utf8))
            var hostKey = ""
            try await own.withRecentSignIn { owner in
                let host = try await owner.createConnectorHost(named: "Host \(part)")
                _ = try await server.assignConnector(ofPlugin: name, toHost: host.host.id)
                let redeemed = try await Self.post(own, "/connector-hosts/redeem", ["code": host.code], key: nil)
                hostKey = try #require(redeemed["key"] as? String)
            }
            let minted = try await Self.post(own, "/connector-hosts/self/connectors/\(name)/key", [:], key: hostKey)
            let connectorServer = try Server(url: own.url, key: try #require(minted["key"] as? String))
            let registered = try await connectorServer.send(
                "POST", "/connectors", body: Data("{\"name\":\"Live \(part)\"}".utf8), timeout: .seconds(30))
            let connector = try #require(
                (try JSONSerialization.jsonObject(with: registered) as? [String: Any])?["id"] as? String)

            let made = try await connectorServer.createInboundEndpoint(
                connector: connector, label: "Live", duplicateHeader: "X-Event-Id")
            #expect(made.duplicateHeader == "x-event-id" && made.retiredAt == nil && made.path.hasPrefix("/inbound/"))
            #expect(try await connectorServer.inboundEndpoints(connector: connector).map(\.id) == [made.id])

            var request = URLRequest(url: own.url.appending(path: String(made.path.dropFirst())))
            request.httpMethod = "POST"
            request.httpBody = Data([1, 2, 3, 255])
            request.setValue("7", forHTTPHeaderField: "X-Event-Id")
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect(
                (response as? HTTPURLResponse)?.statusCode == 200 || (response as? HTTPURLResponse)?.statusCode == 202)

            let page = try await connectorServer.inboundDeliveries(connector: connector, state: .pending)
            let delivery = try #require(page.deliveries.first)
            #expect(delivery.method == "POST" && delivery.size == 4 && delivery.outcome == nil)
            #expect(delivery.headers.contains { $0.name == "x-event-id" && $0.value == "7" })
            #expect(
                try await connectorServer.inboundDeliveryBody(connector: connector, delivery: delivery.id)
                    == Data([1, 2, 3, 255]))

            let marked = try await connectorServer.markInboundDeliveriesHandled(
                connector: connector, ids: [delivery.id], outcome: .processed)
            #expect(marked.first?.outcome == .processed && marked.first?.handledAt != nil)
            #expect(try await connectorServer.inboundDeliveries(connector: connector).deliveries.isEmpty)
            #expect(
                try await connectorServer.inboundDeliveries(connector: connector, state: .any).deliveries.count == 1)

            let retired = try await connectorServer.retire(inboundEndpoint: made.id, ofConnector: connector)
            #expect(retired.retiredAt != nil)
            let missing = await Self.failure {
                try await connectorServer.inboundDeliveryBody(connector: connector, delivery: "missing")
            }
            #expect(missing?.ownerRefusal == .deliveryNotFound, "\(String(describing: missing))")
        }
    }

    @Test func anOwnerAppSignedInOnADeviceMakesAKeyThatKeepsDetailsOnItems() async throws {
        try await Self.against { own in
            try await inIsolatedKeychainAsync { keychain, _ async throws in
                let authorization = try Self.ownerApp(own, keychain)
                let credential = try await LiveSignIn.deviceSignIn(authorization, own)
                #expect(credential.scopesLeftOut.isEmpty, "\(credential.scopesLeftOut)")
                try await Self.makeAKeyThatKeepsDetails(try Server(url: own.url, credential: credential), own)
                _ = try await authorization.signOut()
            }
        }
    }

    @Test func anOwnerWhoTurnsDownTheDetailsAppsKeepIsSignedInWithTheRest() async throws {
        try await Self.against { own in
            try await inIsolatedKeychainAsync { keychain, _ async throws in
                let authorization = try Self.ownerApp(own, keychain)
                let less = try await authorization.signIn(
                    browser: LiveSignIn.browserApproval(on: own, turningDown: Self.details))
                #expect(less.scopesLeftOut == Self.details)
                try await Self.makeNoKeyThatKeepsDetails(try Server(url: own.url, credential: less))
                _ = try await authorization.signOut()
            }
        }
    }

    @Test func aSignInKeptFromBeforeTheDetailsAppsKeepWorksAsItIsUntilTheOwnerApprovesThem() async throws {
        try await Self.against { own in
            try await inIsolatedKeychainAsync { keychain, _ async throws in
                _ = try await Self.ownerApp(own, keychain, without: Self.details)
                    .signIn(browser: LiveSignIn.browserApproval(on: own))
                let authorization = try Self.ownerApp(own, keychain)
                let kept = try #require(try authorization.credential())
                #expect(Set(kept.scopes).isDisjoint(with: Self.details) && kept.grants(.keysMint))
                let app = try Server(url: own.url, credential: kept)
                try await Self.makeNoKeyThatKeepsDetails(app)

                await #expect(throws: SignInError.denied) {
                    try await authorization.signIn(
                        browser: LiveSignIn.browserApproval(on: own, turningDown: Self.details))
                }
                try await Self.makeNoKeyThatKeepsDetails(app)

                let all = try await authorization.signIn(browser: LiveSignIn.browserApproval(on: own))
                #expect(all.scopesLeftOut.isEmpty && Set(all.scopes).isSuperset(of: Self.details), "\(all.scopes)")
                try await Self.makeAKeyThatKeepsDetails(try Server(url: own.url, credential: all), own)
                _ = try await authorization.signOut()
            }
        }
    }

    private static let details = ["extension.*:read", "extension.*:write"]

    private static func ownerApp(_ own: OwnServer, _ keychain: Keychain, without left: [String] = []) throws
        -> Authorization
    {
        var client = Authorization.Client.owner(
            name: "marfa-swift owner access live tests",
            redirect: URL(string: "com.withmarfa.marfa-swift.tests:/signed-in"))
        client.scopes.removeAll { left.contains($0) }
        return try Authorization(server: own.url, client: client, keychain: keychain, service: LiveSignIn.service)
    }

    private static let detailsKey = NewAPIKey(
        label: "Keeps details", source: "live-details", permissions: [], typePermissions: ["core.note": .write],
        extensionPermissions: ["*": .write])

    private static func makeAKeyThatKeepsDetails(_ app: Server, _ own: OwnServer) async throws {
        let made = try await app.createKey(detailsKey)
        #expect(made.key.extensionPermissions == ["*": .write])
        let keyed = try Server(url: own.url, key: made.secret)
        let note = try await keyed.send(
            "POST", "/items", body: Data(#"{"type":"core.note","properties":{"title":"Kept"}}"#.utf8),
            timeout: .seconds(30))
        let answer = try JSONDecoder().decode(JSONValue.self, from: note)
        let id = try #require(answer.object?["item"]?.object?["id"]?.string)
        _ = try await keyed.send(
            "PUT", "/items/\(id)/extensions/app.live", body: Data(#"{"pinned":true}"#.utf8), timeout: .seconds(30))
        let kept = try await Client(keyed).getItemExtension(path: .init(id: id, namespace: "app.live")).ok.body.json
        #expect(kept.document?.additionalProperties["pinned"]?.value as? Bool == true)
    }

    private static func makeNoKeyThatKeepsDetails(_ app: Server) async throws {
        let refused = await failure { try await app.createKey(detailsKey) }
        guard case .forbidden(_, _, let answer)? = refused else {
            Issue.record("a key reaching details was not refused: \(String(describing: refused))")
            return
        }
        #expect(answer?.details?.object?["required_scope"]?.string == "extension.*:write")
        #expect(try await app.apiKeys().allSatisfy { $0.label != detailsKey.label })
    }

    private static func post(_ own: OwnServer, _ path: String, _ body: [String: String], key: String?) async throws
        -> [String: Any]
    {
        var request = URLRequest(url: own.url.appending(path: String(path.dropFirst())))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(String(marfaContractVersion), forHTTPHeaderField: "X-Marfa-Contract")
        if let key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let (data, _) = try await URLSession.shared.data(for: request)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func failure(_ call: () async throws -> some Any) async -> MarfaError? {
        do {
            _ = try await call()
            return nil
        } catch {
            return error as? MarfaError
        }
    }
}
