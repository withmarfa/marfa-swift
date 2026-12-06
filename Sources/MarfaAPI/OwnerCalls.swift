import Foundation
import Marfa

protocol WireName: Hashable {
    static var known: [(name: String, value: Self)] { get }
    static func unknown(_ name: String) -> Self
    var unknownName: String? { get }
}

extension WireName {
    init(wire name: String) {
        self = Self.known.first { $0.name == name }?.value ?? Self.unknown(name)
    }

    var wire: String {
        unknownName ?? Self.known.first { $0.value == self }?.name ?? ""
    }
}

extension Server {
    func ownerID(_ id: String, _ what: String) throws(MarfaError) -> String {
        guard !id.isEmpty else { throw .invalid(message: "\(what) is not empty") }
        return Server.segment(id)
    }

    func ownerSend(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: JSONValue? = nil,
        instanceID: String? = nil, timeout: Duration
    ) async throws(MarfaError) -> Data {
        try await connectorWrite(method, path, query: query, body: body, instanceID: instanceID, timeout: timeout)
    }

    func ownerRead<Model>(
        _ call: String, _ data: Data, _ read: (JSONObject) throws -> Model
    ) throws(MarfaError) -> Model {
        try connectorParse(call, data, read)
    }

    func ownerPage(after cursor: String?, limit: Int?, maximum: Int, _ what: String) throws(MarfaError)
        -> [URLQueryItem]
    {
        var query: [URLQueryItem] = []
        if let limit {
            guard (1...maximum).contains(limit) else {
                throw .invalid(message: "a page of \(what) holds 1 to \(maximum)")
            }
            query.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        return query
    }
}

extension JSONObject {
    func optionalObject(_ key: String) throws -> JSONObject? {
        switch self[key] {
        case nil, .null?: return nil
        case .object(let object)?: return object
        default: throw ConnectorReadFault()
        }
    }

    func truth(_ key: String) throws -> Bool {
        guard let value = self[key]?.bool else { throw ConnectorReadFault() }
        return value
    }

    func optionalCount(_ key: String) throws -> Int? {
        switch self[key] {
        case nil, .null?: return nil
        case .integer(let value)?:
            guard let count = Int(exactly: value) else { throw ConnectorReadFault() }
            return count
        default: throw ConnectorReadFault()
        }
    }

    func strings(_ key: String) throws -> [String] {
        guard let values = self[key]?.array else { throw ConnectorReadFault() }
        return try values.map {
            guard let text = $0.string else { throw ConnectorReadFault() }
            return text
        }
    }

    func levels(_ key: String) throws -> [String: AccessLevel] {
        guard let object = self[key]?.object else { throw ConnectorReadFault() }
        var levels: [String: AccessLevel] = [:]
        for member in object.members {
            guard let name = member.value.string else { throw ConnectorReadFault() }
            levels[member.key] = AccessLevel(rawValue: name)
        }
        return levels
    }

    func next() throws -> String? { try optionalText("next_cursor") }
}

extension JSONValue {
    static func texts(_ values: [String]) -> JSONValue { .array(values.map(JSONValue.string)) }

    static func levels(_ levels: [String: AccessLevel]) -> JSONValue {
        .object(
            JSONObject(
                members: levels.sorted { $0.key < $1.key }.map {
                    JSONMember(key: $0.key, value: .string($0.value.rawValue))
                }))
    }
}

/// A change to a value that can also be cleared.
public enum Replacement<Value: Sendable & Hashable>: Sendable, Hashable {
    case set(Value)
    case clear
}

extension Optional {
    func member(_ key: String, _ encode: (Wrapped) -> JSONValue) -> [JSONMember] {
        map { [JSONMember(key: key, value: encode($0))] } ?? []
    }
}

extension Replacement {
    static func member(_ replacement: Replacement<Value>?, _ key: String, _ encode: (Value) -> JSONValue)
        -> [JSONMember]
    {
        switch replacement {
        case nil: []
        case .clear?: [JSONMember(key: key, value: .null)]
        case .set(let value)?: [JSONMember(key: key, value: encode(value))]
        }
    }
}

func isoText(_ date: Date) -> String { ServerDates.text(date) }

/// An access a key or an app can hold on a kind of thing, as the server names it.
public enum AccessLevel: Sendable, Hashable, WireName {
    case read
    case write
    /// No access, which a type map can state to cut off a type a wider entry would give.
    case none
    /// A level this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: AccessLevel)] = [("read", .read), ("write", .write), ("none", .none)]
    static func unknown(_ name: String) -> AccessLevel { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    public var rawValue: String { wire }
}

/// Why the server refused an owner call, for the refusals an app tells apart.
///
/// A refusal every call can meet stays a ``MarfaError`` case: ``MarfaError/validation(code:message:details:server:)``,
/// ``MarfaError/forbidden(code:message:server:)`` (the permission a call lacks is `server.details.required_scope`),
/// ``MarfaError/confirmationRequired(maxAgeSeconds:message:server:)`` for a call that needs a sign-in from the last
/// fifteen minutes, ``MarfaError/instanceChanged(message:server:)`` and
/// ``MarfaError/rateLimited(code:message:retryAfterSeconds:server:)``. A connector the server does not know stays
/// ``ConnectorRefusal/connectorNotFound``.
public enum OwnerRefusal: Sendable, Hashable {
    /// No sign-in has that ID (404 `sign_in_not_found`).
    case signInNotFound
    /// No passkey has that ID (404 `passkey_not_found`).
    case passkeyNotFound
    /// No key the caller reaches has that ID, or it is revoked or has expired (404 `key_not_found`).
    case keyNotFound
    /// No app grant has that ID (404 `grant_not_found`).
    case grantNotFound
    /// No `app.<vendor>` namespace or no client of that ID (404 `not_found` from an app vendor call).
    case appVendorNotFound
    /// No webhook the caller reaches has that ID (404 `webhook_not_found`).
    case webhookNotFound
    /// No edge type has that ID (404 `edge_type_not_found`).
    case edgeTypeNotFound
    /// The connector has no inbound endpoint with that ID (404 `endpoint_not_found`).
    case endpointNotFound
    /// The connector has no inbound delivery with that ID (404 `delivery_not_found`).
    case deliveryNotFound
    /// A webhook changed since the version sent, and nothing was written (409 `version_conflict`).
    ///
    /// `currentVersion` is the version to read the webhook again at; `nil` where the server named none.
    case webhookVersionConflict(currentVersion: Int?)
    /// An app's access is not what ``Server/narrow(grant:to:expecting:timeout:)`` expected, and nothing was narrowed (409 `conflict` with neither `details.source` nor `details.reason`).
    case grantChanged
    /// Another live key holds the `source` the new key named as its own (409 `conflict` naming `details.source`).
    case keySourceTaken(source: String?)
    /// Edges of the edge type still exist, and the delete did not force (409 `edge_type_in_use`).
    case edgeTypeInUse
    /// A plugin's connector or a live key holds the source (409 `connector_source_held`).
    case sourceHeld(plugin: String?, keyID: String?)
    /// The app holds more than `cap` items, so the ending that removes its data stopped and ended nothing (400
    /// `bulk_cap_exceeded`).
    case bulkCapExceeded(cap: Int?)
    /// A folder, view, webhook or table column outside the namespace names a type of the data (409 `type_in_use`).
    case typeInUse
    /// Another type names a type of the data as its parent (409 `type_has_subtypes`).
    case typeHasSubtypes
    /// The state the folder is in allows no revoke, as for a folder already revoked (400 `invalid_transition`).
    case invalidTransition
    /// The instance does not allow a webhook to reach an address that is not public (400 `validation_error` naming
    /// `allow_private_addresses`).
    ///
    /// The owner can allow it in the instance's settings, which asks for a sign-in from the last fifteen minutes.
    case privateAddressRefused
    /// The delivery cannot be sent again (409 `conflict` with `details.reason`).
    case redeliveryRefused(reason: WebhookRedeliveryReason)
}

extension MarfaError {
    /// What an owner call was refused for, or `nil` for every other error.
    public var ownerRefusal: OwnerRefusal? {
        switch self {
        case .notFound("sign_in_not_found", _, _): .signInNotFound
        case .notFound("passkey_not_found", _, _): .passkeyNotFound
        case .notFound("key_not_found", _, _): .keyNotFound
        case .notFound("grant_not_found", _, _): .grantNotFound
        case .notFound("not_found", _, _): .appVendorNotFound
        case .notFound("webhook_not_found", _, _): .webhookNotFound
        case .notFound("edge_type_not_found", _, _): .edgeTypeNotFound
        case .notFound("endpoint_not_found", _, _): .endpointNotFound
        case .notFound("delivery_not_found", _, _): .deliveryNotFound
        case .versionConflict(_, let server):
            .webhookVersionConflict(
                currentVersion: server?.details?.object?["version"]?.integer.flatMap { Int(exactly: $0) })
        case .server(409, "conflict", _, let details, _):
            if let source = details?.object?["source"] {
                .keySourceTaken(source: source.string)
            } else if let reason = details?.object?["reason"]?.string {
                .redeliveryRefused(reason: WebhookRedeliveryReason(reason))
            } else {
                .grantChanged
            }
        case .server(409, "edge_type_in_use", _, _, _): .edgeTypeInUse
        case .server(409, "connector_source_held", _, let details, _):
            .sourceHeld(plugin: details?.object?["plugin"]?.string, keyID: details?.object?["key_id"]?.string)
        case .server(400, "bulk_cap_exceeded", _, let details, _):
            .bulkCapExceeded(cap: details?.object?["cap"]?.integer.flatMap { Int(exactly: $0) })
        case .validation("bulk_cap_exceeded", _, _, let server):
            .bulkCapExceeded(cap: server?.details?.object?["cap"]?.integer.flatMap { Int(exactly: $0) })
        case .server(409, "type_in_use", _, _, _): .typeInUse
        case .server(409, "type_has_subtypes", _, _, _): .typeHasSubtypes
        case .validation("invalid_transition", _, _, _), .server(400, "invalid_transition", _, _, _): .invalidTransition
        case .validation("validation_error", let message, _, _) where message.contains("allow_private_addresses"):
            .privateAddressRefused
        default: nil
        }
    }
}
