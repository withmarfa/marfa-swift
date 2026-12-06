import Foundation
import Marfa

/// An event a webhook can send.
public enum WebhookEvent: Sendable, Hashable, WireName {
    case itemCreated
    case itemUpdated
    case itemTrashed
    case itemRestored
    case itemPurged
    case itemStateChanged
    case metadataChanged
    case rowsChanged
    case edgeCreated
    case edgeUpdated
    case edgeDeleted
    case attentionRaised
    /// An event this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: WebhookEvent)] = [
        ("item.created", .itemCreated), ("item.updated", .itemUpdated), ("item.trashed", .itemTrashed),
        ("item.restored", .itemRestored), ("item.purged", .itemPurged), ("item.state_changed", .itemStateChanged),
        ("metadata.changed", .metadataChanged), ("rows.changed", .rowsChanged), ("edge.created", .edgeCreated),
        ("edge.updated", .edgeUpdated), ("edge.deleted", .edgeDeleted), ("attention.raised", .attentionRaised),
    ]
    static func unknown(_ name: String) -> WebhookEvent { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    public var rawValue: String { wire }
}

/// Whether a key or an app registered a webhook.
public enum WebhookMakerKind: Sendable, Hashable, WireName {
    case key
    case app
    /// A kind this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: WebhookMakerKind)] = [("key", .key), ("app", .app)]
    static func unknown(_ name: String) -> WebhookMakerKind { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }
}

/// The credential that registered a webhook.
public struct WebhookMaker: Sendable, Hashable {
    public let kind: WebhookMakerKind
    /// The key ID or the OAuth client ID.
    public let id: String
    /// `nil` where the maker's name is no longer available.
    public let name: String?
}

/// A webhook, as the server shows it: the secret is never in it.
public struct Webhook: Sendable, Hashable, Identifiable {
    public let id: String
    public let url: URL
    public let events: [WebhookEvent]
    /// The type, with its subtypes, or the pattern whose item events are sent; `nil` for every type.
    public let typeFilter: String?
    public let isActive: Bool
    /// Send it with a change, which is refused with ``OwnerRefusal/changedSinceRead(currentVersion:)`` once the
    /// webhook has moved on.
    public let version: Int
    public let createdAt: Date
    public let updatedAt: Date
    /// `nil` where the answer names no maker, as a create and a secret replacement do.
    public let maker: WebhookMaker?
}

/// A webhook with the signing secret the server shows only when it makes or replaces one.
///
/// Printing, dumping or reflecting the value shows neither the secret nor any other member but the webhook's ID.
public struct CreatedWebhook: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public let webhook: Webhook
    /// Keep it where the receiver can read it, not in a log.
    public let secret: String

    public var description: String { "CreatedWebhook(id: \(webhook.id))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["id": webhook.id]) }
}

/// Where a delivery stands.
public enum WebhookDeliveryStatus: Sendable, Hashable, WireName {
    case pending
    case succeeded
    case failed
    case canceled
    /// A status this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: WebhookDeliveryStatus)] = [
        ("pending", .pending), ("succeeded", .succeeded), ("failed", .failed), ("canceled", .canceled),
    ]
    static func unknown(_ name: String) -> WebhookDeliveryStatus { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }
}

/// One event sent, or tried, to a webhook's URL.
public struct WebhookDelivery: Sendable, Hashable, Identifiable {
    public let id: String
    public let webhookID: String
    public let status: WebhookDeliveryStatus
    public let event: WebhookEvent
    /// What the receiver answered on the latest attempt; `nil` where it gave no answer or none has run.
    public let statusCode: Int?
    public let attempt: Int
    public let succeeded: Bool
    public let error: String?
    public let createdAt: Date
}

/// A page of a webhook's deliveries, newest first.
public struct WebhookDeliveryPage: Sendable, Hashable {
    public let deliveries: [WebhookDelivery]
    /// Pass it as `after` for the next page; `nil` at the end.
    public let next: String?
}

/// Why the server would not redeliver.
public enum WebhookRedeliveryReason: Sendable, Hashable, WireName {
    case webhookInactive
    case credentialUnavailable
    case deliveryNotFailed
    case deliveryExpired
    case backlogFull
    /// A reason this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: WebhookRedeliveryReason)] = [
        ("webhook_inactive", .webhookInactive), ("credential_unavailable", .credentialUnavailable),
        ("delivery_not_failed", .deliveryNotFailed), ("delivery_expired", .deliveryExpired),
        ("backlog_full", .backlogFull),
    ]
    static func unknown(_ name: String) -> WebhookRedeliveryReason { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    init(_ name: String) { self.init(wire: name) }
}

extension Server {
    /// The webhooks the credential can read.
    public func webhooks(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> [Webhook] {
        let data = try await send("GET", "/webhooks", timeout: timeout)
        return try wholeList("the webhooks", data, Server.webhook)
    }

    /// One webhook.
    ///
    /// Throws ``OwnerRefusal/webhookNotFound``.
    public func webhook(id: String, timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> Webhook {
        let data = try await send("GET", "/webhooks/\(try ownerID(id, "a webhook's ID"))", timeout: timeout)
        return try connectorParse("a webhook", data, Server.webhook)
    }

    /// Makes a webhook that sends `events` to `url`, and answers it with its secret.
    ///
    /// `secret` is at least 32 characters; leave it out and the server makes one. A webhook with no events or a
    /// shorter secret throws ``MarfaError/invalid(message:)`` and sends nothing. A URL the instance will not reach
    /// throws ``OwnerRefusal/privateAddressRefused`` for an address that is not public, and a key or app that already
    /// holds the most webhooks throws ``OwnerRefusal/webhookCap(cap:)``. Needs `webhooks.manage`.
    public func createWebhook(
        url: URL, events: [WebhookEvent], typeFilter: String? = nil, secret: String? = nil,
        expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> CreatedWebhook {
        guard !events.isEmpty else { throw .invalid(message: "a webhook names at least one event") }
        try Server.checkSecret(secret)
        var members = [
            JSONMember(key: "url", value: .string(url.absoluteString)),
            JSONMember(key: "events", value: .texts(events.map(\.rawValue))),
        ]
        members += typeFilter.member("type_filter") { .string($0) }
        members += secret.member("secret") { .string($0) }
        let data = try await ownerWrite(
            "POST", "/webhooks", body: .object(JSONObject(members: members)), instanceID: instanceID, timeout: timeout)
        return try Server.created(self, data)
    }

    /// Changes a webhook, and answers it.
    ///
    /// A member left `nil` keeps its value.
    ///
    /// `version` is the one last read. A webhook changed since throws ``OwnerRefusal/changedSinceRead(currentVersion:)``
    /// and nothing is written.
    public func updateWebhook(
        id: String, version: Int, url: URL? = nil, events: [WebhookEvent]? = nil,
        typeFilter: Replacement<String>? = nil,
        isActive: Bool? = nil, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> Webhook {
        if let events, events.isEmpty { throw .invalid(message: "a webhook names at least one event") }
        let path = "/webhooks/\(try ownerID(id, "a webhook's ID"))"
        var members = [JSONMember(key: "version", value: .integer(Int64(version)))]
        members += url.member("url") { .string($0.absoluteString) }
        members += events.member("events") { .texts($0.map(\.rawValue)) }
        members += Replacement.member(typeFilter, "type_filter") { .string($0) }
        members += isActive.member("active") { .bool($0) }
        let data = try await ownerWrite(
            "PATCH", path, body: .object(JSONObject(members: members)), instanceID: instanceID, timeout: timeout)
        return try connectorParse("a webhook", data, Server.webhook)
    }

    /// Deletes a webhook and its pending deliveries.
    ///
    /// Throws ``OwnerRefusal/webhookNotFound``.
    public func deleteWebhook(
        id: String, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) {
        _ = try await ownerWrite(
            "DELETE", "/webhooks/\(try ownerID(id, "a webhook's ID"))", instanceID: instanceID, timeout: timeout)
    }

    /// Replaces a webhook's signing secret, and answers it with the new one.
    ///
    /// Leave `secret` out and the server makes one. Sends of the webhook from now on, retries included, use it.
    /// `version` makes a stale call throw ``OwnerRefusal/changedSinceRead(currentVersion:)``.
    public func replaceWebhookSecret(
        id: String, secret: String? = nil, version: Int? = nil, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> CreatedWebhook {
        try Server.checkSecret(secret)
        let path = "/webhooks/\(try ownerID(id, "a webhook's ID"))/secret"
        var members = secret.member("secret") { .string($0) }
        members += version.member("version") { .integer(Int64($0)) }
        let data = try await ownerWrite(
            "POST", path, body: .object(JSONObject(members: members)), instanceID: instanceID, timeout: timeout)
        return try Server.created(self, data)
    }

    /// A page of a webhook's deliveries, newest first, without their payloads.
    ///
    /// `limit` is 1 to 200.
    public func webhookDeliveries(
        id: String, after cursor: String? = nil, limit: Int? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> WebhookDeliveryPage {
        let path = "/webhooks/\(try ownerID(id, "a webhook's ID"))/deliveries"
        let query = try ownerPage(after: cursor, limit: limit, maximum: 200, "deliveries")
        let data = try await send("GET", path, query: query, timeout: timeout)
        return try connectorParse("the deliveries", data) { object in
            WebhookDeliveryPage(deliveries: try object.entries("data").map(Server.delivery), next: try object.next())
        }
    }

    /// Queues a failed delivery again at the webhook's current URL, and answers it.
    ///
    /// A delivery that cannot be sent again throws ``OwnerRefusal/redeliveryRefused(reason:)``.
    public func redeliver(
        delivery id: String, ofWebhook webhookID: String, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> WebhookDelivery {
        let path =
            "/webhooks/\(try ownerID(webhookID, "a webhook's ID"))/deliveries/\(try ownerID(id, "a delivery's ID"))/redeliver"
        let data = try await ownerWrite("POST", path, instanceID: instanceID, timeout: timeout)
        return try connectorParse("a delivery", data, Server.delivery)
    }

    private static func checkSecret(_ secret: String?) throws(MarfaError) {
        if let secret, secret.unicodeScalars.count < 32 {
            throw .invalid(message: "a webhook secret is at least 32 characters")
        }
    }

    private static func created(_ server: Server, _ data: Data) throws(MarfaError) -> CreatedWebhook {
        try server.connectorParse("a webhook", data) {
            CreatedWebhook(webhook: try Server.webhook($0), secret: try $0.text("secret"))
        }
    }

    private static func webhook(_ object: JSONObject) throws -> Webhook {
        guard let url = URL(string: try object.text("url")) else { throw ConnectorReadFault() }
        return Webhook(
            id: try object.text("id"), url: url, events: try object.texts("events").map(WebhookEvent.init(rawValue:)),
            typeFilter: try object.optionalText("type_filter"), isActive: try object.flag("active"),
            version: try object.count("version"), createdAt: try object.date("created_at"),
            updatedAt: try object.date("updated_at"),
            maker: try object.optionalObject("maker").map {
                WebhookMaker(
                    kind: WebhookMakerKind(wire: try $0.text("kind")), id: try $0.text("id"),
                    name: try $0.optionalText("name"))
            })
    }

    private static func delivery(_ object: JSONObject) throws -> WebhookDelivery {
        WebhookDelivery(
            id: try object.text("id"), webhookID: try object.text("webhook_id"),
            status: WebhookDeliveryStatus(wire: try object.text("status")),
            event: WebhookEvent(rawValue: try object.text("event_type")),
            statusCode: try object.optionalCount("status_code"),
            attempt: try object.count("attempt"), succeeded: try object.flag("succeeded"),
            error: try object.optionalText("error"), createdAt: try object.date("created_at"))
    }
}
