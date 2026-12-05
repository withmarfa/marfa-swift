import Foundation
import Marfa

/// Where a field of a mapped type gets its value.
public enum ConnectorMappingField: Sendable, Hashable {
    /// A field of the kind's own type.
    case from(String)
    /// A value the target field takes.
    case fixed(JSONValue)
    /// Jinja text the connector renders, which fills only a field of type `string`.
    case template(String)
    /// An entry in a form this build does not know, kept exactly as the server gave it.
    case other(JSONValue)

    init(_ value: JSONValue) {
        if case .object(let object) = value, object.count == 1 {
            switch (object[0].key, object[0].value) {
            case ("from", .string(let name)): self = .from(name)
            case ("fixed", let fixed): self = .fixed(fixed)
            case ("template", .string(let text)): self = .template(text)
            default: self = .other(value)
            }
        } else {
            self = .other(value)
        }
    }

    var json: JSONValue {
        switch self {
        case .from(let name): ["from": .string(name)]
        case .fixed(let value): ["fixed": value]
        case .template(let text): ["template": .string(text)]
        case .other(let value): value
        }
    }
}

/// Where the service's tags land.
public enum ConnectorMappingTags: Sendable, Hashable {
    /// As Marfa tags, the default.
    case marfa
    /// Nowhere: no tags come in.
    case omit
    /// In a field of the target type that holds a list of text.
    case field(String)
    /// A choice in a form this build does not know, kept exactly as the server gave it.
    case other(JSONValue)

    init(_ value: JSONValue) {
        switch value {
        case .string("marfa"): self = .marfa
        case .string("none"): self = .omit
        case .object(let object) where object.count == 1 && object["field"]?.string != nil:
            self = .field(object["field"]?.string ?? "")
        default: self = .other(value)
        }
    }

    var json: JSONValue {
        switch self {
        case .marfa: "marfa"
        case .omit: "none"
        case .field(let name): ["field": .string(name)]
        case .other(let value): value
        }
    }
}

/// The tier a new item of a kind takes.
public enum ConnectorMappingTier: Sendable, Hashable {
    case feed
    case library
    /// A tier this build does not know, as the server names it.
    case other(String)

    init(_ text: String) {
        switch text {
        case "feed": self = .feed
        case "library": self = .library
        default: self = .other(text)
        }
    }

    var text: String {
        switch self {
        case .feed: "feed"
        case .library: "library"
        case .other(let text): text
        }
    }
}

/// What one kind of a connector brings, as the owner maps it.
///
/// A member is `nil` where the entry holds none. A save fills a left-out member with its default, so send back every
/// member the answer held. ``unknownMembers`` keeps the members this build does not read, and a member of a known name
/// in a form it does not read, to send back unchanged.
public struct ConnectorMappingKind: Sendable, Hashable {
    /// Whether the kind comes in.
    public var enabled: Bool?
    /// The type the kind lands as.
    public var targetType: String?
    public var tier: ConnectorMappingTier?
    /// A status word of the kind's own type mapped to one of the target type.
    public var statusOverrides: [String: String]?
    /// Each field of the target type, by name, and where its value comes from.
    public var fields: [String: ConnectorMappingField]?
    /// Only on a kind that declares tags.
    public var tags: ConnectorMappingTags?
    /// Whether the service's favorite becomes the `favorite` tag, only on a kind that declares it.
    public var favorite: Bool?
    /// Whether the connector may read, write and delete the owner's items of the target type, only on a `both` kind.
    public var ownerItems: Bool?
    public var unknownMembers: JSONObject

    public init(
        enabled: Bool? = nil, targetType: String? = nil, tier: ConnectorMappingTier? = nil,
        statusOverrides: [String: String]? = nil, fields: [String: ConnectorMappingField]? = nil,
        tags: ConnectorMappingTags? = nil, favorite: Bool? = nil, ownerItems: Bool? = nil,
        unknownMembers: JSONObject = [:]
    ) {
        self.enabled = enabled
        self.targetType = targetType
        self.tier = tier
        self.statusOverrides = statusOverrides
        self.fields = fields
        self.tags = tags
        self.favorite = favorite
        self.ownerItems = ownerItems
        self.unknownMembers = unknownMembers
    }

    init(_ object: JSONObject) {
        var rest = object
        func take<Value>(_ key: String, _ read: (JSONValue) -> Value?) -> Value? {
            guard let value = rest[key], let found = read(value) else { return nil }
            rest[key] = nil
            return found
        }
        enabled = take("enabled", \.bool)
        targetType = take("target_type", \.string)
        tier = take("tier") { $0.string.map(ConnectorMappingTier.init) }
        statusOverrides = take("status_overrides") { value in
            guard let object = value.object else { return nil }
            let pairs = object.compactMap { entry in entry.value.string.map { (entry.key, $0) } }
            return pairs.count == object.count ? Self.distinct(pairs) : nil
        }
        fields = take("fields") { value in
            value.object.flatMap { Self.distinct($0.map { ($0.key, ConnectorMappingField($0.value)) }) }
        }
        tags = take("tags") { ConnectorMappingTags($0) }
        favorite = take("favorite", \.bool)
        ownerItems = take("owner_items", \.bool)
        unknownMembers = rest
    }

    // Swift compares keys by canonical equivalence, so two keys the server keeps apart can be equal here.
    fileprivate static func distinct<Value>(_ pairs: [(String, Value)]) -> [String: Value]? {
        var result: [String: Value] = [:]
        for (key, value) in pairs {
            guard result.updateValue(value, forKey: key) == nil else { return nil }
        }
        return result
    }

    var json: JSONValue {
        var object = unknownMembers
        if let enabled { object["enabled"] = .bool(enabled) }
        if let targetType { object["target_type"] = .string(targetType) }
        if let tier { object["tier"] = .string(tier.text) }
        if let statusOverrides {
            object["status_overrides"] = .object(
                JSONObject(statusOverrides.sorted { $0.key < $1.key }.map { ($0.key, JSONValue.string($0.value)) }))
        }
        if let fields {
            object["fields"] = .object(JSONObject(fields.sorted { $0.key < $1.key }.map { ($0.key, $0.value.json) }))
        }
        if let tags { object["tags"] = tags.json }
        if let favorite { object["favorite"] = .bool(favorite) }
        if let ownerItems { object["owner_items"] = .bool(ownerItems) }
        return .object(object)
    }
}

/// A rewrite of existing items the owner asked for, until the connector clears it.
public struct ConnectorPendingRewrite: Sendable, Hashable {
    /// The request's number, which rises and is never given again.
    public let number: Int
    /// The mapping's version when the rewrite was asked for.
    public let version: Int
    public let kinds: [String]
    /// Each kind's types the rewrite moves its items from.
    public let from: [String: [String]]
    public let requestedAt: Date
}

/// A plugin connector's mapping: the owner's choice for each kind it brings.
///
/// Edit the kinds of the mapping read and save it back: ``Server/saveConnectorMapping(_:ofPlugin:expecting:timeout:)``
/// sends only ``version`` and ``kinds``, each kind with its own unknown members whole, so a member of a kind this build
/// does not read is not lost.
public struct ConnectorMapping: Sendable, Hashable {
    /// The mapping's version, `0` until one is saved.
    ///
    /// A save names the version it was made from, and the server refuses a stale one.
    public var version: Int
    public var kinds: [String: ConnectorMappingKind]
    /// The rewrites waiting on the connector.
    ///
    /// A save does not send them.
    public let rewrites: [ConnectorPendingRewrite]
    /// The members of the mapping this build does not read, which a save does not send.
    public var unknownMembers: JSONObject

    public init(
        version: Int, kinds: [String: ConnectorMappingKind], unknownMembers: JSONObject = [:]
    ) {
        self.version = version
        self.kinds = kinds
        self.rewrites = []
        self.unknownMembers = unknownMembers
    }

    init(
        version: Int, kinds: [String: ConnectorMappingKind], rewrites: [ConnectorPendingRewrite],
        unknownMembers: JSONObject
    ) {
        self.version = version
        self.kinds = kinds
        self.rewrites = rewrites
        self.unknownMembers = unknownMembers
    }
}

/// How many items a rewrite of one kind reaches.
public struct ConnectorRewriteCount: Sendable, Hashable {
    public let targetType: String
    public let count: Int
}

/// What asking for a rewrite of a connector's items counted, and, unless it was a dry run, stored.
public struct ConnectorRewrite: Sendable, Hashable {
    public let isDryRun: Bool
    /// The stored request's number, or `nil` for a dry run.
    public let number: Int?
    public let version: Int
    public let kinds: [String: ConnectorRewriteCount]
}

/// How far a mapping preview has got.
public enum ConnectorPreviewStatus: Sendable, Hashable {
    case pending
    case ready
    case failed
    /// A status this build does not know, as the server names it.
    case other(String)

    init(_ text: String) {
        switch text {
        case "pending": self = .pending
        case "ready": self = .ready
        case "failed": self = .failed
        default: self = .other(text)
        }
    }

    var text: String {
        switch self {
        case .pending: "pending"
        case .ready: "ready"
        case .failed: "failed"
        case .other(let text): text
        }
    }
}

/// An item as it would land under a mapping, as the connector rendered it.
public struct ConnectorPreviewResult: Sendable, Hashable {
    /// The type the item would land as.
    public let type: String
    /// The fields the item would land with, by the target type's field names, exactly as the connector sent them.
    public let properties: JSONObject
    public let title: String?
    public let tags: [String]?
    /// The ID of the item the connector rendered, or `nil` where it rendered from its service or sent none.
    public let sourceItem: String?
}

/// A request for the connector to render one kind on one of its items.
public struct ConnectorPreview: Sendable, Hashable, Identifiable {
    public let id: String
    public let kind: String
    public let itemID: String?
    /// The draft entry the preview was asked under, or `nil` for the mapping in force.
    public let mapping: ConnectorMappingKind?
    public let status: ConnectorPreviewStatus
    /// The connector's answer, or `nil` until `status` is ready.
    public let result: ConnectorPreviewResult?
    /// Why the connector could not render it, once it failed.
    public let error: String?
    public let createdAt: Date
    /// The server drops the preview then: 10 minutes after it was asked for.
    public let expiresAt: Date
    public let answeredAt: Date?
}

extension Server {
    /// The mapping of the plugin's connector: each kind's entry, the rewrites waiting, and its version.
    ///
    /// Until one is saved, each kind takes its default at version `0`. Needs `connectors.manage`.
    public func connectorMapping(ofPlugin name: String, timeout: Duration = Server.defaultTimeout)
        async throws(MarfaError) -> ConnectorMapping
    {
        let data = try await send("GET", try Server.pluginPath(name, "/connector/mapping"), timeout: timeout)
        return try connectorParse("a connector's mapping", data, Server.readMapping)
    }

    /// Replaces the mapping of the plugin's connector with `mapping`, judged against the types as they stand.
    ///
    /// A save is the whole mapping: a member it leaves out takes its default. Saving changes no item; the connector
    /// applies the mapping to what it writes next. Throws ``ConnectorRefusal/mappingStale(currentVersion:)`` when
    /// `mapping.version` is not the current one. Needs `connectors.manage`.
    @discardableResult
    public func saveConnectorMapping(
        _ mapping: ConnectorMapping, ofPlugin name: String, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorMapping {
        let path = try Server.pluginPath(name, "/connector/mapping")
        let body: JSONObject = [
            "version": .integer(Int64(mapping.version)),
            "kinds": .object(JSONObject(mapping.kinds.sorted { $0.key < $1.key }.map { ($0.key, $0.value.json) })),
        ]
        let data = try await connectorWrite("PUT", path, body: .object(body), instanceID: instanceID, timeout: timeout)
        return try connectorParse("a connector's mapping", data, Server.readMapping)
    }

    /// Counts the connector's items a rewrite would move onto each kind's target type and, unless `dryRun`, stores a
    /// request to rewrite them.
    ///
    /// Items already on the target type are not counted, and a kind that is off counts 0. `kinds` limits it to those
    /// kinds, else every enabled kind. The connector reads the request from the mapping's rewrites and clears it.
    /// Needs `connectors.manage`.
    public func rewriteConnectorItems(
        ofPlugin name: String, kinds: [String]? = nil, dryRun: Bool, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorRewrite {
        let path = try Server.pluginPath(name, "/connector/mapping/rewrite")
        var body: JSONObject = ["dry_run": .bool(dryRun)]
        if let kinds { body["kinds"] = .array(kinds.map(JSONValue.string)) }
        let data = try await connectorWrite("POST", path, body: .object(body), instanceID: instanceID, timeout: timeout)
        let wire: RewriteWire = try connectorDecode("a rewrite of a connector's items", data)
        return ConnectorRewrite(
            isDryRun: wire.dryRun, number: wire.number, version: wire.version,
            kinds: wire.kinds.mapValues { .init(targetType: $0.targetType, count: $0.count) })
    }

    /// Asks the plugin's connector to render `kind` on one of its items, and answers the preview, pending.
    ///
    /// `itemID` names an item of the connector's source, and `mapping` a draft of the kind's entry to render under,
    /// in place of the mapping in force. Poll ``mappingPreview(id:ofPlugin:timeout:)`` for the answer. Throws
    /// ``ConnectorRefusal/previewsFull(limit:)`` while the plugin holds 20 previews waiting. Needs `connectors.manage`.
    public func createMappingPreview(
        ofPlugin name: String, kind: String, itemID: String? = nil, mapping: ConnectorMappingKind? = nil,
        expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorPreview {
        let path = try Server.pluginPath(name, "/connector/previews")
        guard !kind.isEmpty else { throw .invalid(message: "a kind's name is not empty") }
        var body: JSONObject = ["kind": .string(kind)]
        if let itemID { body["item_id"] = .string(itemID) }
        if let mapping { body["mapping"] = mapping.json }
        let data = try await connectorWrite("POST", path, body: .object(body), instanceID: instanceID, timeout: timeout)
        return try connectorParse("a mapping preview", data, Server.readPreview)
    }

    /// The plugin's mapping previews that have not expired, oldest first, only those with `status` where given.
    ///
    /// The server holds at most 20 per plugin, so there is one answer. Needs `connectors.manage`.
    public func mappingPreviews(
        ofPlugin name: String, status: ConnectorPreviewStatus? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> [ConnectorPreview] {
        let path = try Server.pluginPath(name, "/connector/previews")
        let query = status.map { [URLQueryItem(name: "status", value: $0.text)] } ?? []
        let data = try await send("GET", path, query: query, timeout: timeout)
        return try connectorParse("the mapping previews", data) { try $0.entries("data").map(Server.readPreview) }
    }

    /// A mapping preview: pending, ready with the fields the connector rendered, or failed with its reason.
    ///
    /// Throws ``ConnectorRefusal/previewNotFound`` once the preview has expired. Needs `connectors.manage`.
    public func mappingPreview(id: String, ofPlugin name: String, timeout: Duration = Server.defaultTimeout)
        async throws(MarfaError) -> ConnectorPreview
    {
        let path = try Server.pluginPath(name, "/connector/previews/\(try Server.connectorID(id, "a preview's ID"))")
        let data = try await send("GET", path, timeout: timeout)
        return try connectorParse("a mapping preview", data, Server.readPreview)
    }

    private static func readMapping(_ object: JSONObject) throws -> ConnectorMapping {
        guard let kinds = object["kinds"]?.object else { throw ConnectorReadFault() }
        var rest = object
        for key in ["version", "kinds", "rewrites"] { rest[key] = nil }
        return ConnectorMapping(
            version: try object.count("version"),
            kinds: try distinctOrFault(
                try kinds.map { entry in
                    guard let kind = entry.value.object else { throw ConnectorReadFault() }
                    return (entry.key, ConnectorMappingKind(kind))
                }),
            rewrites: try object.entries("rewrites").map { rewrite in
                guard let from = rewrite["from"]?.object else { throw ConnectorReadFault() }
                return ConnectorPendingRewrite(
                    number: try rewrite.count("number"), version: try rewrite.count("version"),
                    kinds: try stringList(rewrite["kinds"]),
                    from: try distinctOrFault(try from.map { ($0.key, try stringList($0.value)) }),
                    requestedAt: try rewrite.date("requested_at"))
            }, unknownMembers: rest)
    }

    private static func readPreview(_ object: JSONObject) throws -> ConnectorPreview {
        var result: ConnectorPreviewResult?
        if let value = object["result"], value != .null {
            guard let found = value.object, let properties = found["properties"]?.object else {
                throw ConnectorReadFault()
            }
            result = ConnectorPreviewResult(
                type: try found.text("type"), properties: properties, title: try found.optionalText("title"),
                tags: try found["tags"].map { try stringList($0) }, sourceItem: try found.optionalText("source_item"))
        }
        var mapping: ConnectorMappingKind?
        if let value = object["mapping"], value != .null {
            guard let found = value.object else { throw ConnectorReadFault() }
            mapping = ConnectorMappingKind(found)
        }
        return ConnectorPreview(
            id: try object.text("id"), kind: try object.text("kind"), itemID: try object.optionalText("item_id"),
            mapping: mapping, status: .init(try object.text("status")), result: result,
            error: try object.optionalText("error"), createdAt: try object.date("created_at"),
            expiresAt: try object.date("expires_at"), answeredAt: try object.optionalDate("answered_at"))
    }

    private static func distinctOrFault<Value>(_ pairs: [(String, Value)]) throws -> [String: Value] {
        guard let result = ConnectorMappingKind.distinct(pairs) else { throw ConnectorReadFault() }
        return result
    }

    private static func stringList(_ value: JSONValue?) throws -> [String] {
        guard let values = value?.array else { throw ConnectorReadFault() }
        return try values.map {
            guard let text = $0.string else { throw ConnectorReadFault() }
            return text
        }
    }
}

private struct RewriteWire: Decodable {
    struct Count: Decodable {
        let targetType: String
        let count: Int

        enum CodingKeys: String, CodingKey {
            case count
            case targetType = "target_type"
        }
    }

    let dryRun: Bool
    let number: Int?
    let version: Int
    let kinds: [String: Count]

    enum CodingKeys: String, CodingKey {
        case number, version, kinds
        case dryRun = "dry_run"
    }
}
