import Foundation
import Marfa

/// What a sign-in is.
public enum SignInKind: Sendable, Hashable {
    case browser
    case app
    case key
    /// A kind this build does not know, as the server names it.
    case other(String)

    init(_ name: String) {
        switch name {
        case "browser": self = .browser
        case "app": self = .app
        case "key": self = .key
        default: self = .other(name)
        }
    }

    var name: String {
        switch self {
        case .browser: "browser"
        case .app: "app"
        case .key: "key"
        case .other(let name): name
        }
    }
}

/// A browser, app or key that can reach Marfa.
public struct SignIn: Sendable, Hashable, Identifiable {
    public let id: String
    public let kind: SignInKind
    /// A key's `label` for a key.
    public let name: String
    public let createdAt: Date
    public let lastUsedAt: Date?
    public let expiresAt: Date?
    public let clientIP: String?
    public let userAgent: String?
    /// The sign-in that made this one, where one did.
    public let mintedBy: String?
}

/// A client that still uses data of an `app.<vendor>` namespace the owner asked to remove.
public struct AppVendorUser: Sendable, Hashable {
    public let clientID: String
    public let name: String
    public let isSignedIn: Bool
    /// How many keys the client holds.
    public let keys: Int
}

/// A namespace whose data was removed while other clients still used it.
public struct VendorStillInUse: Sendable, Hashable {
    public let vendor: String
    public let users: [AppVendorUser]
}

/// What ending a sign-in or revoking an app grant did besides ending it.
public struct SignInEnding: Sendable, Hashable {
    /// One entry for each namespace whose data the call removed, with the clients that still used it.
    public let vendorsStillInUse: [VendorStillInUse]
}

/// A sign-in that ``Server/endSignIns(ofKind:keeping:revokingKeys:data:expecting:timeout:)`` could not end.
public struct SignInEndFailure: Sendable, Hashable {
    public let id: String
    public let error: MarfaError
}

/// How ending every sign-in of a kind went, one by one.
public struct SignInsEnded: Sendable, Hashable {
    /// The IDs the server ended.
    public let ended: [String]
    public let failed: [SignInEndFailure]
}

/// A passkey the owner signs in with.
public struct OwnerPasskey: Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String?
    public let createdAt: Date
    public let lastUsedAt: Date?
}

extension Server {
    /// Every browser, app and key that can reach Marfa.
    ///
    /// Needs `sign_ins.manage`.
    public func signIns(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> [SignIn] {
        let data = try await send("GET", "/owner/sign-ins", timeout: timeout)
        return try connectorParse("the sign-ins", data) { try $0.entries("data").map(Server.signIn) }
    }

    /// Renames an app or a key, and answers the sign-in.
    ///
    /// Needs `sign_ins.manage`.
    ///
    /// Throws ``OwnerRefusal/signInNotFound``.
    public func rename(
        signIn id: String, to name: String, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> SignIn {
        let path = "/owner/sign-ins/\(try ownerID(id, "a sign-in's ID"))"
        let data = try await ownerWrite(
            "PATCH", path, body: ["name": .string(name)], instanceID: instanceID, timeout: timeout)
        return try connectorParse("a sign-in", data, Server.signIn)
    }

    /// Ends the sign-in `id` at once, even this client's own.
    ///
    /// `revokingKeys` also revokes the keys an app made, and `data` removes an app's data; the server refuses
    /// ``AppDataOnDisconnect/remove(_:)`` for a browser or a key and ends nothing, and refuses it with
    /// ``OwnerRefusal/bulkCapExceeded(cap:)`` while the app holds more than 1,000 items. Needs `sign_ins.manage`.
    @discardableResult
    public func end(
        signIn id: String, revokingKeys: Bool = false, data removal: AppDataOnDisconnect = .keep,
        expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> SignInEnding {
        let path = "/owner/sign-ins/\(try ownerID(id, "a sign-in's ID"))"
        let data = try await ownerWrite(
            "DELETE", path, query: Server.endingQuery(revokingKeys, removal), instanceID: instanceID, timeout: timeout)
        return try Server.ending(self, data)
    }

    /// Ends every sign-in of `kind` except those in `keeping`, one at a time, and says how each went.
    ///
    /// It reads the list first, so a sign-in made while it runs is not ended. Pass this client's own sign-in in
    /// `keeping` to stay signed in. A failure of one call, a rate limit included, does not stop the rest; a failure of
    /// the list throws.
    public func endSignIns(
        ofKind kind: SignInKind, keeping kept: Set<String> = [], revokingKeys: Bool = false,
        data removal: AppDataOnDisconnect = .keep, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> SignInsEnded {
        var ended: [String] = []
        var failed: [SignInEndFailure] = []
        for signIn in try await signIns(timeout: timeout) where signIn.kind == kind && !kept.contains(signIn.id) {
            do throws(MarfaError) {
                try await end(
                    signIn: signIn.id, revokingKeys: revokingKeys, data: removal, expecting: instanceID,
                    timeout: timeout)
                ended.append(signIn.id)
            } catch {
                failed.append(SignInEndFailure(id: signIn.id, error: error))
            }
        }
        return SignInsEnded(ended: ended, failed: failed)
    }

    /// Every registered owner passkey, oldest first.
    ///
    /// Needs the owner's browser session or `sign_ins.manage`.
    public func ownerPasskeys(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> [OwnerPasskey] {
        let data = try await send("GET", "/owner/passkeys", timeout: timeout)
        return try connectorParse("the passkeys", data) { try $0.entries("data").map(Server.passkey) }
    }

    /// Renames a passkey, and answers it.
    ///
    /// Needs `sign_ins.manage`, or the owner's browser session signed in within fifteen minutes. Throws
    /// ``OwnerRefusal/passkeyNotFound``.
    public func rename(
        passkey id: String, to name: String, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> OwnerPasskey {
        let path = "/owner/passkeys/\(try ownerID(id, "a passkey's ID"))"
        let data = try await ownerWrite(
            "PATCH", path, body: ["name": .string(name)], instanceID: instanceID, timeout: timeout)
        return try connectorParse("a passkey", data, Server.passkey)
    }

    /// Deletes a passkey so it cannot sign in again; sign-ins already made stay.
    ///
    /// Needs `sign_ins.manage`, or the owner's browser session signed in within fifteen minutes. Throws
    /// ``OwnerRefusal/passkeyNotFound``.
    public func deleteOwnerPasskey(
        id: String, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) {
        let path = "/owner/passkeys/\(try ownerID(id, "a passkey's ID"))"
        _ = try await ownerWrite("DELETE", path, instanceID: instanceID, timeout: timeout)
    }

    /// The address where the owner signs in and adds a passkey in their browser.
    ///
    /// It carries no credential.
    ///
    /// Needs `sign_ins.manage`.
    public func passkeyAddURL(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> URL {
        let data = try await send("GET", "/owner/passkeys/add-url", timeout: timeout)
        return try connectorParse("the passkey link", data) {
            guard let url = URL(string: try $0.text("url")) else { throw ConnectorReadFault() }
            return url
        }
    }

    static func endingQuery(_ revokingKeys: Bool, _ removal: AppDataOnDisconnect) -> [URLQueryItem] {
        var query: [URLQueryItem] = []
        if revokingKeys { query.append(URLQueryItem(name: "revoke_keys", value: "true")) }
        if case .remove = removal { query.append(URLQueryItem(name: "remove_data", value: "true")) }
        return query
    }

    static func ending(_ server: Server, _ data: Data) throws(MarfaError) -> SignInEnding {
        try server.connectorParse("the end of a sign-in", data) { object in
            guard object["data"] != nil else { return SignInEnding(vendorsStillInUse: []) }
            return SignInEnding(
                vendorsStillInUse: try object.entries("data").map { vendor in
                    VendorStillInUse(
                        vendor: try vendor.text("vendor"),
                        users: try vendor.entries("still_used_by").map { user in
                            AppVendorUser(
                                clientID: try user.text("client_id"), name: try user.text("name"),
                                isSignedIn: try user.flag("signed_in"), keys: try user.count("keys"))
                        })
                })
        }
    }

    private static func signIn(_ object: JSONObject) throws -> SignIn {
        SignIn(
            id: try object.text("id"), kind: SignInKind(try object.text("kind")), name: try object.text("name"),
            createdAt: try object.date("created_at"), lastUsedAt: try object.optionalDate("last_used_at"),
            expiresAt: try object.optionalDate("expires_at"), clientIP: try object.optionalText("client_ip"),
            userAgent: try object.optionalText("user_agent"), mintedBy: try object.optionalText("minted_by"))
    }

    private static func passkey(_ object: JSONObject) throws -> OwnerPasskey {
        OwnerPasskey(
            id: try object.text("id"), name: try object.optionalText("name"), createdAt: try object.date("created_at"),
            lastUsedAt: try object.optionalDate("last_used_at"))
    }
}
