import Foundation
import Marfa

/// An address where a sender posts to a connector without a credential.
///
/// Printing, dumping or reflecting the value shows no `path`, which is the credential.
public struct InboundEndpoint: Sendable, Hashable, Identifiable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable
{
    public let id: String
    public let connectorID: String
    public let label: String?
    /// The header, lowercased, whose value identifies a delivery; `nil` where none is set.
    public let duplicateHeader: String?
    /// A path on the instance.
    ///
    /// It is whole only in the answer that created the endpoint; later it ends in the last four
    /// characters.
    public let path: String
    public let createdAt: Date
    public let retiredAt: Date?

    public var description: String { "InboundEndpoint(id: \(id), connectorID: \(connectorID))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "id": id, "connectorID": connectorID, "label": label as Any, "duplicateHeader": duplicateHeader as Any,
                "createdAt": createdAt, "retiredAt": retiredAt as Any,
            ], displayStyle: .struct)
    }
}

/// How a connector handled an inbound delivery.
public enum InboundOutcome: Sendable, Hashable, WireName {
    case processed
    case duplicate
    case rejected
    /// An outcome this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: InboundOutcome)] = [
        ("processed", .processed), ("duplicate", .duplicate), ("rejected", .rejected),
    ]
    static func unknown(_ name: String) -> InboundOutcome { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }
}

/// Why an inbound delivery's signature is in doubt.
public enum InboundSignature: Sendable, Hashable, WireName {
    /// Marfa holds the delivery unchecked, out of the pending list, because the connector's signing secret did not read
    /// when it arrived.
    case held
    /// Marfa checked a held delivery, it did not verify, and Marfa marked it rejected.
    case failed
    /// A state this build does not know, as the server names it; treat it as not verified.
    case other(String)

    static let known: [(name: String, value: InboundSignature)] = [("held", .held), ("failed", .failed)]
    static func unknown(_ name: String) -> InboundSignature { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }
}

/// Which inbound deliveries to list.
public enum InboundDeliveryState: String, Sendable, Hashable {
    case pending
    case handled
    case any
}

/// A header of an inbound delivery; names are lowercase.
public struct InboundHeader: Sendable, Hashable {
    public let name: String
    public let value: String
}

/// The earliest retained delivery with the same duplicate-header value.
public struct InboundDuplicate: Sendable, Hashable {
    public let id: String
    /// `nil` while the earlier delivery is pending.
    public let outcome: InboundOutcome?
}

/// A request a sender posted to an inbound endpoint.
///
/// Its body is read with
/// ``Server/inboundDeliveryBody(connector:delivery:timeout:)``.
public struct InboundDelivery: Sendable, Hashable, Identifiable {
    public let id: String
    public let endpointID: String
    public let receivedAt: Date
    public let method: String
    public let query: String
    public let headers: [InboundHeader]
    /// The body's size in bytes.
    public let size: Int
    /// The body's SHA-256, in hex.
    public let sha256: String
    public let duplicateOf: InboundDuplicate?
    /// `nil` while the delivery is pending or held.
    public let handledAt: Date?
    /// `nil` while the delivery is pending or held.
    public let outcome: InboundOutcome?
    /// `nil` for a delivery whose signature is not in doubt.
    ///
    /// The server lists a ``InboundSignature/held`` delivery only for ``InboundDeliveryState/any``, refuses its body, and
    /// refuses to mark it handled.
    public let signature: InboundSignature?
}

/// A page of inbound deliveries, oldest first.
public struct InboundDeliveryPage: Sendable, Hashable {
    public let deliveries: [InboundDelivery]
    /// Pass it as `after` for the next page; `nil` at the end.
    public let next: String?
}

extension Server {
    /// Makes an inbound endpoint for the connector, and answers it with its whole `path`.
    ///
    /// `duplicateHeader` is a header name; `label` is 1 to 200 characters. Either left malformed throws
    /// ``MarfaError/invalid(message:)`` and sends nothing. Throws ``ConnectorRefusal/connectorNotFound``.
    ///
    /// Only the connector's own key can make an endpoint; the owner's key throws
    /// ``MarfaError/forbidden(code:message:server:)``.
    public func createInboundEndpoint(
        connector id: String, label: String? = nil, duplicateHeader: String? = nil,
        expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> InboundEndpoint {
        let path = "/connectors/\(try Server.connectorID(id, "a connector's ID"))/endpoints"
        if let label, !(1...200).contains(label.count) {
            throw .invalid(message: "an endpoint's label is 1 to 200 characters")
        }
        if let duplicateHeader, !Server.isHeaderName(duplicateHeader) {
            throw .invalid(message: "a duplicate header is a header name of 1 to 100 characters")
        }
        let members = label.member("label") { .string($0) } + duplicateHeader.member("duplicate_header") { .string($0) }
        let data = try await ownerWrite(
            "POST", path, body: .object(JSONObject(members: members)), instanceID: instanceID, timeout: timeout)
        return try connectorParse("an inbound endpoint", data, Server.endpoint)
    }

    /// The connector's inbound endpoints, retired ones included.
    public func inboundEndpoints(
        connector id: String, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> [InboundEndpoint] {
        let data = try await send(
            "GET", "/connectors/\(try Server.connectorID(id, "a connector's ID"))/endpoints", timeout: timeout)
        return try connectorParse("the inbound endpoints", data) { try $0.entries("data").map(Server.endpoint) }
    }

    /// Retires an endpoint so it takes no more requests, and answers it.
    ///
    /// Throws ``OwnerRefusal/endpointNotFound``.
    public func retire(
        inboundEndpoint id: String, ofConnector connector: String, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> InboundEndpoint {
        let path =
            "/connectors/\(try Server.connectorID(connector, "a connector's ID"))/endpoints/\(try ownerID(id, "an endpoint's ID"))"
        let data = try await ownerWrite("DELETE", path, instanceID: instanceID, timeout: timeout)
        return try connectorParse("an inbound endpoint", data, Server.endpoint)
    }

    /// A page of the deliveries the connector received, oldest first, without their bodies.
    ///
    /// Without `state`, only deliveries not yet handled. `limit` is 1 to 200.
    public func inboundDeliveries(
        connector id: String, state: InboundDeliveryState? = nil, endpointID: String? = nil,
        after cursor: String? = nil,
        limit: Int? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> InboundDeliveryPage {
        let path = "/connectors/\(try Server.connectorID(id, "a connector's ID"))/deliveries"
        var query = try ownerPage(after: cursor, limit: limit, maximum: 200, "deliveries")
        if let state { query.append(URLQueryItem(name: "state", value: state.rawValue)) }
        if let endpointID { query.append(URLQueryItem(name: "endpoint_id", value: endpointID)) }
        let data = try await send("GET", path, query: query, timeout: timeout)
        return try connectorParse("the inbound deliveries", data) { object in
            InboundDeliveryPage(deliveries: try object.entries("data").map(Server.inbound), next: try object.next())
        }
    }

    /// A delivery's body exactly as it arrived.
    ///
    /// Throws ``OwnerRefusal/deliveryNotFound``.
    public func inboundDeliveryBody(
        connector id: String, delivery: String, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> Data {
        let path =
            "/connectors/\(try Server.connectorID(id, "a connector's ID"))/deliveries/\(try ownerID(delivery, "a delivery's ID"))/body"
        return try await send("GET", path, timeout: timeout)
    }

    /// Marks deliveries handled with `outcome`, and answers them in the order named.
    ///
    /// The first mark stands: a delivery marked again comes back unchanged. `ids` holds 1 to 200 IDs.
    public func markInboundDeliveriesHandled(
        connector id: String, ids: [String], outcome: InboundOutcome, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> [InboundDelivery] {
        let path = "/connectors/\(try Server.connectorID(id, "a connector's ID"))/deliveries/handled"
        guard (1...200).contains(ids.count) else { throw .invalid(message: "a batch marks 1 to 200 deliveries") }
        let body = JSONValue.object(
            JSONObject(members: [
                JSONMember(key: "ids", value: .texts(ids)), JSONMember(key: "outcome", value: .string(outcome.wire)),
            ]))
        let data = try await ownerWrite("POST", path, body: body, instanceID: instanceID, timeout: timeout)
        return try connectorParse("the marked deliveries", data) { try $0.entries("data").map(Server.inbound) }
    }

    private static func isHeaderName(_ name: String) -> Bool {
        let allowed = Set("!#$%&'*+.^_`|~-" + "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        return (1...100).contains(name.count) && name.allSatisfy(allowed.contains)
    }

    private static func endpoint(_ object: JSONObject) throws -> InboundEndpoint {
        InboundEndpoint(
            id: try object.text("id"), connectorID: try object.text("connector_id"),
            label: try object.optionalText("label"), duplicateHeader: try object.optionalText("duplicate_header"),
            path: try object.text("path"), createdAt: try object.date("created_at"),
            retiredAt: try object.optionalDate("retired_at"))
    }

    private static func inbound(_ object: JSONObject) throws -> InboundDelivery {
        guard let pairs = object["headers"]?.array else { throw ConnectorReadFault() }
        let headers = try pairs.map { pair -> InboundHeader in
            guard let parts = pair.array, parts.count == 2, let name = parts[0].string, let value = parts[1].string
            else {
                throw ConnectorReadFault()
            }
            return InboundHeader(name: name, value: value)
        }
        return InboundDelivery(
            id: try object.text("id"), endpointID: try object.text("endpoint_id"),
            receivedAt: try object.date("received_at"), method: try object.text("method"),
            query: try object.text("query"), headers: headers, size: try object.count("size"),
            sha256: try object.text("sha256"),
            duplicateOf: try object.optionalObject("duplicate_of").map {
                InboundDuplicate(
                    id: try $0.text("id"), outcome: try $0.optionalText("outcome").map(InboundOutcome.init(wire:)))
            },
            handledAt: try object.optionalDate("handled_at"),
            outcome: try object.optionalText("outcome").map(InboundOutcome.init(wire:)),
            signature: try object.optionalText("signature").map(InboundSignature.init(wire:)))
    }
}
