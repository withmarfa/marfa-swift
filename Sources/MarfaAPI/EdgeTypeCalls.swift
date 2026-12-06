import Foundation
import Marfa
import Synchronization

/// How many edges of an edge type an item can hold.
public enum EdgeCardinality: String, Sendable, Hashable, CaseIterable {
    case oneToOne = "one-to-one"
    case oneToMany = "one-to-many"
    case manyToOne = "many-to-one"
    case manyToMany = "many-to-many"
}

/// What deleting an end of an edge does.
public enum EdgeCascade: String, Sendable, Hashable, CaseIterable {
    case cascade
    case orphan
    case block
    case withHosts = "with-hosts"
}

/// An edge type to register, or to widen in place with `evolveConstraints`.
public struct NewEdgeType: Sendable, Hashable {
    public var id: String
    public var label: String?
    public var reverseLabel: String?
    public var description: String?
    public var cardinality: EdgeCardinality
    public var fromTypeConstraints: [String]?
    public var toTypeConstraints: [String]?
    public var cascadeOnDelete: EdgeCascade?
    /// The properties an edge can carry, by name, as the server's `EdgePropertyDefinition` states them.
    public var propertySchema: JSONObject?
    public var reverseName: String?
    public var writtenFrom: EdgeWrittenFrom?
    /// `true` updates a registered type's endpoints and labels in place; `false` registers a new type.
    public var evolveConstraints: Bool

    public init(
        id: String, label: String? = nil, reverseLabel: String? = nil, description: String? = nil,
        cardinality: EdgeCardinality, fromTypeConstraints: [String]? = nil, toTypeConstraints: [String]? = nil,
        cascadeOnDelete: EdgeCascade? = nil, propertySchema: JSONObject? = nil, reverseName: String? = nil,
        writtenFrom: EdgeWrittenFrom? = nil, evolveConstraints: Bool = false
    ) {
        self.id = id
        self.label = label
        self.reverseLabel = reverseLabel
        self.description = description
        self.cardinality = cardinality
        self.fromTypeConstraints = fromTypeConstraints
        self.toTypeConstraints = toTypeConstraints
        self.cascadeOnDelete = cascadeOnDelete
        self.propertySchema = propertySchema
        self.reverseName = reverseName
        self.writtenFrom = writtenFrom
        self.evolveConstraints = evolveConstraints
    }
}

/// An edge type as registered, and whether the call made it.
public struct EdgeTypeRegistration: Sendable, Hashable {
    public let edgeType: EdgeType
    /// `false` where the call widened a registered type with ``NewEdgeType/evolveConstraints``.
    public let isNew: Bool
}

extension Server {
    /// Every edge type the server holds.
    public func edgeTypes(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> [EdgeType] {
        let data = try await send("GET", "/edge-types", timeout: timeout)
        return try connectorParse("the edge types", data) { try $0.entries("data").map(Server.edgeType) }
    }

    /// Registers an edge type, and answers it as the server stored it.
    ///
    /// The ID is under the credential's own namespace, and one already registered is refused with a 409 `conflict`
    /// unless `evolveConstraints` is set. An empty ID throws ``MarfaError/invalid(message:)`` and sends
    /// nothing.
    public func register(
        edgeType new: NewEdgeType, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> EdgeTypeRegistration {
        guard !new.id.isEmpty else { throw .invalid(message: "an edge type's ID is not empty") }
        var members = [JSONMember(key: "id", value: .string(new.id))]
        members += new.label.member("label") { .string($0) }
        members += new.reverseLabel.member("reverse_label") { .string($0) }
        members += new.description.member("description") { .string($0) }
        members.append(JSONMember(key: "cardinality", value: .string(new.cardinality.rawValue)))
        members += new.fromTypeConstraints.member("from_type_constraints") { .texts($0) }
        members += new.toTypeConstraints.member("to_type_constraints") { .texts($0) }
        members += new.cascadeOnDelete.member("cascade_on_delete") { .string($0.rawValue) }
        members += new.propertySchema.member("property_schema") { .object($0) }
        members += new.reverseName.member("reverse_name") { .string($0) }
        members += new.writtenFrom.member("written_from") { .string(Server.writtenFromName($0)) }
        if new.evolveConstraints { members.append(JSONMember(key: "evolve_constraints", value: .bool(true))) }
        let body: String
        do {
            body = try JSONValue.object(JSONObject(members: members)).json()
        } catch {
            throw .invalid(message: "the request holds a value JSON cannot carry")
        }
        let status = Mutex<UInt16>(0)
        let data = try await send(
            "POST", "/edge-types", headers: try Server.instanceHeaders(instanceID), body: Data(body.utf8),
            timeout: timeout
        ) { code, _ in
            status.withLock { $0 = code }
            return (200..<300).contains(code)
        }
        return EdgeTypeRegistration(
            edgeType: try connectorParse("an edge type", data, Server.edgeType), isNew: status.withLock { $0 } == 201)
    }

    /// Deletes the edge type `id`.
    ///
    /// With `force`, it is deleted while edges of it exist, and they keep naming it. Without it, edges that exist
    /// throw ``OwnerRefusal/edgeTypeInUse``. Throws ``OwnerRefusal/edgeTypeNotFound``.
    public func delete(
        edgeType id: String, force: Bool = false, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) {
        let path = "/edge-types/\(try ownerID(id, "an edge type's ID"))"
        let query = force ? [URLQueryItem(name: "force", value: "true")] : []
        _ = try await ownerWrite("DELETE", path, query: query, instanceID: instanceID, timeout: timeout)
    }

    private static func writtenFromName(_ from: EdgeWrittenFrom) -> String {
        switch from {
        case .from: "from"
        case .to: "to"
        case .none: "none"
        }
    }

    private static func edgeType(_ object: JSONObject) throws -> EdgeType {
        let id = try object.text("id")
        let written: EdgeWrittenFrom
        switch try object.optionalText("written_from") {
        case nil, "from"?: written = .from
        case "to"?: written = .to
        case "none"?: written = .none
        default: throw ConnectorReadFault()
        }
        var properties: [TypeField] = []
        for member in try object.optionalObject("property_schema")?.members ?? [] {
            guard case .object(let definition) = member.value else { throw ConnectorReadFault() }
            properties.append(
                TypeField(
                    name: member.key, type: try definition.text("type"),
                    required: try definition["required"] == nil ? false : definition.flag("required"),
                    description: try definition.optionalText("description"), declaredBy: id, definition: definition))
        }
        return EdgeType(
            id: id, label: try object.text("label"), reverseLabel: try object.optionalText("reverse_label"),
            description: try object.optionalText("description"), cardinality: try object.text("cardinality"),
            reverseName: try object.optionalText("reverse_name"), writtenFrom: written,
            fromTypeConstraints: try object.texts("from_type_constraints"),
            toTypeConstraints: try object.texts("to_type_constraints"),
            cascadeOnDelete: try object.text("cascade_on_delete"), properties: properties,
            shipped: try object.flag("shipped"), acyclic: try object.flag("acyclic"), flat: try object.flag("flat"))
    }
}
