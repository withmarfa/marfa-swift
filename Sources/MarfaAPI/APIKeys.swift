import Foundation
import Marfa

/// A permission an API key can hold beyond its access to types, edges and metadata.
public enum KeyPermission: Sendable, Hashable, WireName {
    case webhooksManage
    case schemaWrite
    case configManage
    case auditRead
    case itemsPurge
    case keysMint
    case grantsManage
    case instanceRead
    case instanceMaintain
    case connectorsHost
    case connectorsManage
    case blobsManage
    case backupsManage
    case signInsManage
    case keysManage
    /// A permission this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: KeyPermission)] = [
        ("webhooks.manage", .webhooksManage), ("schema.write", .schemaWrite), ("config.manage", .configManage),
        ("audit.read", .auditRead), ("items.purge", .itemsPurge), ("keys.mint", .keysMint),
        ("grants.manage", .grantsManage), ("instance.read", .instanceRead), ("instance.maintain", .instanceMaintain),
        ("connectors.host", .connectorsHost), ("connectors.manage", .connectorsManage),
        ("blobs.manage", .blobsManage), ("backups.manage", .backupsManage), ("sign_ins.manage", .signInsManage),
        ("keys.manage", .keysManage),
    ]
    static func unknown(_ name: String) -> KeyPermission { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    public var rawValue: String { wire }
}

/// The tier a key writes to when a write names none.
public enum KeyTier: Sendable, Hashable, WireName {
    case library
    case feed
    /// A tier this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: KeyTier)] = [("library", .library), ("feed", .feed)]
    static func unknown(_ name: String) -> KeyTier { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    public var rawValue: String { wire }
}

/// An API key, without its secret.
public struct APIKey: Sendable, Hashable, Identifiable {
    public let id: String
    public let label: String
    /// The `source` the key's writes carry.
    public let source: String
    /// The sources the key may write under.
    public let sources: [String]
    public let permissions: [KeyPermission]
    /// The app that made the key, where an app did.
    public let oauthClientID: String?
    public let defaultTier: KeyTier
    /// Access by item type, or `*` for every type.
    public let typePermissions: [String: AccessLevel]
    public let extensionPermissions: [String: AccessLevel]
    public let edgePermissions: [String: AccessLevel]
    public let metadataPermissions: [String: AccessLevel]
    /// Access by profile field (`name`, `username`, `email`, `avatar`), or `*`.
    public let profilePermissions: [String: AccessLevel]
    /// The key's overrides of the instance's enforcement settings, as the server holds them.
    public let enforcementOverride: JSONValue?
    public let createdAt: Date
    public let expiresAt: Date?
    public let lastUsedAt: Date?
}

/// A key made by ``Server/createKey(_:expecting:timeout:)``, with the secret the server shows once.
///
/// Printing, dumping or reflecting the value shows neither the secret nor any other member but the key's ID.
public struct CreatedAPIKey: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public let key: APIKey
    /// The plaintext key.
    ///
    /// The server does not show it again; keep it in the keychain, not in a log.
    public let secret: String

    public var description: String { "CreatedAPIKey(id: \(key.id))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["id": key.id]) }
}

/// What a new key holds.
///
/// A member left `nil` is not sent.
///
/// A key made with none of `permissions`, the four access maps and `sources` gets everything the maker holds; one made
/// with any of them holds only what they name.
public struct NewAPIKey: Sendable, Hashable {
    public var label: String
    public var source: String
    public var sources: [String]?
    public var permissions: [KeyPermission]?
    public var defaultTier: KeyTier?
    public var typePermissions: [String: AccessLevel]?
    public var extensionPermissions: [String: AccessLevel]?
    public var edgePermissions: [String: AccessLevel]?
    public var metadataPermissions: [String: AccessLevel]?
    public var profilePermissions: [String: AccessLevel]?
    public var enforcementOverride: JSONValue?
    public var expiresAt: Date?
    /// Whether the key is the owner's rather than the maker's, so ending the maker's access does not end it.
    public var ownerKey: Bool

    public init(
        label: String, source: String, sources: [String]? = nil, permissions: [KeyPermission]? = nil,
        defaultTier: KeyTier? = nil, typePermissions: [String: AccessLevel]? = nil,
        extensionPermissions: [String: AccessLevel]? = nil, edgePermissions: [String: AccessLevel]? = nil,
        metadataPermissions: [String: AccessLevel]? = nil, profilePermissions: [String: AccessLevel]? = nil,
        enforcementOverride: JSONValue? = nil, expiresAt: Date? = nil, ownerKey: Bool = false
    ) {
        self.label = label
        self.source = source
        self.sources = sources
        self.permissions = permissions
        self.defaultTier = defaultTier
        self.typePermissions = typePermissions
        self.extensionPermissions = extensionPermissions
        self.edgePermissions = edgePermissions
        self.metadataPermissions = metadataPermissions
        self.profilePermissions = profilePermissions
        self.enforcementOverride = enforcementOverride
        self.expiresAt = expiresAt
        self.ownerKey = ownerKey
    }
}

/// What to change on a key.
///
/// A member left `nil` stays as it is; each other member replaces its value.
public struct APIKeyChanges: Sendable, Hashable {
    public var label: String?
    public var source: String?
    public var sources: [String]?
    public var permissions: [KeyPermission]?
    public var defaultTier: KeyTier?
    public var typePermissions: [String: AccessLevel]?
    public var extensionPermissions: [String: AccessLevel]?
    public var edgePermissions: [String: AccessLevel]?
    public var metadataPermissions: [String: AccessLevel]?
    public var profilePermissions: [String: AccessLevel]?
    public var enforcementOverride: Replacement<JSONValue>?
    public var expiresAt: Replacement<Date>?
    /// Whether the server refuses a change that would widen the key's access.
    public var narrowOnly: Bool?

    public init(
        label: String? = nil, source: String? = nil, sources: [String]? = nil, permissions: [KeyPermission]? = nil,
        defaultTier: KeyTier? = nil, typePermissions: [String: AccessLevel]? = nil,
        extensionPermissions: [String: AccessLevel]? = nil, edgePermissions: [String: AccessLevel]? = nil,
        metadataPermissions: [String: AccessLevel]? = nil, profilePermissions: [String: AccessLevel]? = nil,
        enforcementOverride: Replacement<JSONValue>? = nil, expiresAt: Replacement<Date>? = nil,
        narrowOnly: Bool? = nil
    ) {
        self.label = label
        self.source = source
        self.sources = sources
        self.permissions = permissions
        self.defaultTier = defaultTier
        self.typePermissions = typePermissions
        self.extensionPermissions = extensionPermissions
        self.edgePermissions = edgePermissions
        self.metadataPermissions = metadataPermissions
        self.profilePermissions = profilePermissions
        self.enforcementOverride = enforcementOverride
        self.expiresAt = expiresAt
        self.narrowOnly = narrowOnly
    }
}

extension Server {
    /// Makes an API key and answers it with its secret, shown only here.
    ///
    /// Needs `keys.mint` or `keys.manage`, and a key holds at most what its maker does. An empty `label` or `source`
    /// throws ``MarfaError/invalid(message:)``. Throws ``OwnerRefusal/keySourceTaken(source:)`` while another live key
    /// holds the `source`.
    public func createKey(
        _ new: NewAPIKey, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> CreatedAPIKey {
        guard !new.label.isEmpty, !new.source.isEmpty else {
            throw .invalid(message: "a key's label and source are not empty")
        }
        var members = [
            JSONMember(key: "label", value: .string(new.label)), JSONMember(key: "source", value: .string(new.source)),
        ]
        members += new.sources.member("sources") { .texts($0) }
        members += new.permissions.member("permissions") { .texts($0.map(\.rawValue)) }
        members += new.defaultTier.member("default_tier") { .string($0.rawValue) }
        members += new.typePermissions.member("type_permissions") { .levels($0) }
        members += new.extensionPermissions.member("extension_permissions") { .levels($0) }
        members += new.edgePermissions.member("edge_permissions") { .levels($0) }
        members += new.metadataPermissions.member("metadata_permissions") { .levels($0) }
        members += new.profilePermissions.member("profile_permissions") { .levels($0) }
        members += new.enforcementOverride.member("enforcement_override") { $0 }
        members += new.expiresAt.member("expires_at") { .string(ServerDates.text($0)) }
        if new.ownerKey { members.append(JSONMember(key: "owner_key", value: true)) }
        let data = try await ownerWrite(
            "POST", "/keys", body: .object(JSONObject(members: members)), instanceID: instanceID, timeout: timeout)
        return try connectorParse("a new key", data) {
            CreatedAPIKey(key: try Server.apiKey($0), secret: try $0.text("key"))
        }
    }

    /// The keys the credential can see: every key with `keys.manage`, else those within its own reach.
    ///
    /// Needs
    /// `keys.mint` or `keys.manage`.
    public func apiKeys(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> [APIKey] {
        let data = try await send("GET", "/keys", timeout: timeout)
        return try connectorParse("the keys", data) { try $0.entries("data").map(Server.apiKey) }
    }

    /// The key that signs this client's calls.
    ///
    /// Any key reads itself, whatever it holds.
    public func currentKey(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> APIKey {
        try connectorParse("the current key", try await send("GET", "/keys/current", timeout: timeout), Server.apiKey)
    }

    /// Changes a key, keeping its secret, and answers it.
    ///
    /// Changes naming nothing throw ``MarfaError/invalid(message:)``. Throws ``OwnerRefusal/keyNotFound`` for a key
    /// out of reach, revoked or expired.
    public func update(
        key id: String, _ changes: APIKeyChanges, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> APIKey {
        var members = changes.label.member("label") { .string($0) }
        members += changes.source.member("source") { .string($0) }
        members += changes.sources.member("sources") { .texts($0) }
        members += changes.permissions.member("permissions") { .texts($0.map(\.rawValue)) }
        members += changes.defaultTier.member("default_tier") { .string($0.rawValue) }
        members += changes.typePermissions.member("type_permissions") { .levels($0) }
        members += changes.extensionPermissions.member("extension_permissions") { .levels($0) }
        members += changes.edgePermissions.member("edge_permissions") { .levels($0) }
        members += changes.metadataPermissions.member("metadata_permissions") { .levels($0) }
        members += changes.profilePermissions.member("profile_permissions") { .levels($0) }
        members += Replacement.member(changes.enforcementOverride, "enforcement_override") { $0 }
        members += Replacement.member(changes.expiresAt, "expires_at") { .string(ServerDates.text($0)) }
        members += changes.narrowOnly.member("narrow_only") { .bool($0) }
        guard !members.isEmpty else { throw .invalid(message: "a key update names something to change") }
        let path = "/keys/\(try ownerID(id, "a key's ID"))"
        let data = try await ownerWrite(
            "PATCH", path, body: .object(JSONObject(members: members)), instanceID: instanceID, timeout: timeout)
        return try connectorParse("a key", data, Server.apiKey)
    }

    /// Revokes a key, which ends its event streams and queued bulk actions.
    ///
    /// Throws ``OwnerRefusal/keyNotFound`` for a key out of reach, already revoked or expired.
    public func revoke(
        key id: String, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) {
        _ = try await ownerWrite(
            "DELETE", "/keys/\(try ownerID(id, "a key's ID"))", instanceID: instanceID, timeout: timeout)
    }

    private static func apiKey(_ object: JSONObject) throws -> APIKey {
        APIKey(
            id: try object.text("id"), label: try object.text("label"), source: try object.text("source"),
            sources: try object.texts("sources"),
            permissions: try object.texts("permissions").map(KeyPermission.init(rawValue:)),
            oauthClientID: try object.optionalText("oauth_client_id"),
            defaultTier: KeyTier(rawValue: try object.text("default_tier")),
            typePermissions: try object.levels("type_permissions"),
            extensionPermissions: try object.levels("extension_permissions"),
            edgePermissions: try object.levels("edge_permissions"),
            metadataPermissions: try object.levels("metadata_permissions"),
            profilePermissions: try object.levels("profile_permissions"),
            enforcementOverride: object["enforcement_override"].flatMap { $0 == .null ? nil : $0 },
            createdAt: try object.date("created_at"), expiresAt: try object.optionalDate("expires_at"),
            lastUsedAt: try object.optionalDate("last_used_at"))
    }
}
