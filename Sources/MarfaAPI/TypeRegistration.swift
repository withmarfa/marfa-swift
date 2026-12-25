import Foundation
import Marfa
import MarfaTypes

/// Registers, changes and removes the server's item types.
extension Client {
    /// Registers an item type, and answers it as the server stored it.
    ///
    /// The type's `id` is under the credential's own namespace, such as `app.readinglist.entry`.
    ///
    /// `instanceID` makes the server refuse with ``MarfaError/instanceChanged(message:server:)`` when another
    /// instance answers here, and register nothing.
    public func register(
        itemType definition: Components.Schemas.TypeDefinitionInput, expecting instanceID: String? = nil
    ) async throws -> Components.Schemas.RegisteredType {
        _ = try Server.instanceHeaders(instanceID)
        return try await answer("registerType") {
            try await registerType(headers: .init(xMarfaInstanceId: instanceID), body: .json(definition)).created.body
                .json
        }
    }

    /// Deletes the item type `id`.
    ///
    /// With `force`, the items, settings and column constraints that name the type are kept, and writes of new
    /// items of it fail until it is registered again. Without it, a type that items, a folder, a view, a webhook or
    /// a table column still names is refused with `MarfaError.server` of status 409 and the code `type_in_use`.
    ///
    /// A `revision` the type has moved past is refused with ``MarfaError/versionConflict(message:server:)``, even
    /// with `force`. `nil` is refused with the code `missing_required_field`, except for a type that does not read,
    /// which has none.
    ///
    /// `instanceID` makes the server refuse with ``MarfaError/instanceChanged(message:server:)`` when another
    /// instance answers here, and delete nothing.
    public func delete(
        itemType id: String, force: Bool = false, revision: String?, expecting instanceID: String? = nil
    ) async throws {
        _ = try Server.instanceHeaders(instanceID)
        try await answer("deleteType") {
            _ = try await deleteType(
                path: .init(id: id), query: .init(force: force ? true : nil, revision: revision),
                headers: .init(xMarfaInstanceId: instanceID)
            ).ok
        }
    }

    /// Checks a definition without registering it: the type as the server would store it, the type it would
    /// replace, and the type with what it inherits.
    ///
    /// `instanceID` makes the server refuse with ``MarfaError/instanceChanged(message:server:)`` when another
    /// instance answers here.
    public func check(
        itemType definition: Components.Schemas.TypeDefinitionInput, expecting instanceID: String? = nil
    ) async throws -> Components.Schemas.NormalizedType {
        _ = try Server.instanceHeaders(instanceID)
        return try await answer("normalizeType") {
            try await normalizeType(headers: .init(xMarfaInstanceId: instanceID), body: .json(definition)).ok.body.json
        }
    }
}

extension Server {
    private static let workedOut = ["own_roles", "conflicts", "creatable", "provenance", "ancestor_guidance"]

    /// Reads the definition the item type `id` declares, with its `revision`, to change and pass to
    /// ``replace(itemType:with:force:expecting:timeout:)``.
    ///
    /// Nothing the type inherits is in it, and a member this build does not know is. A number that ``JSONValue``
    /// cannot hold exactly, such as 18446744073709551615, throws ``MarfaError/decoding(message:)``.
    public func definition(ofItemType id: String, timeout: Duration = Server.defaultTimeout) async throws(MarfaError)
        -> JSONObject
    {
        let path = "/types/\(try ownerID(id, "an item type's ID"))"
        if let declared = try await declaredDefinition(of: id, timeout: timeout) { return declared }
        _ = try await send("GET", path, timeout: timeout)
        guard let declared = try await declaredDefinition(of: id, timeout: timeout) else {
            throw .decoding(
                message: "\(origin) reads the type \(id) but lists no revision for it, so it cannot be replaced")
        }
        return declared
    }

    /// Replaces the definition of the item type `id`, with its fields and columns in the order `definition` gives, and
    /// answers it as the server stored it.
    ///
    /// Start from ``definition(ofItemType:timeout:)``: a member left out is removed from the type. A type changed
    /// since that `revision` is refused with ``MarfaError/versionConflict(message:server:)``, and a definition with
    /// no `revision` with the code `missing_required_field`, except for a type that does not read, which has none.
    ///
    /// A change that removes or retypes a table or column that rows hold is refused with the code `type_in_use`,
    /// unless `force` is set, which keeps those rows as they are. ``MarfaError/decoding(message:)`` means the type was
    /// replaced and this build cannot read the answer.
    public func replace(
        itemType id: String, with definition: JSONObject, force: Bool = false, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> Components.Schemas.RegisteredType {
        let data = try await ownerWrite(
            "PUT", "/types/\(try ownerID(id, "an item type's ID"))",
            query: force ? [URLQueryItem(name: "force", value: "true")] : [], body: .object(definition),
            instanceID: instanceID, timeout: timeout)
        return try await answer("replaceType") {
            try JSONDecoder().decode(Components.Schemas.RegisteredType.self, from: data)
        }
    }

    private func declaredDefinition(of id: String, timeout: Duration) async throws(MarfaError) -> JSONObject? {
        let data = try await send("GET", "/types", timeout: timeout)
        guard let page = try? JSONValue.reading([UInt8](data)), let entries = page.value.object?["data"]?.array else {
            throw .decoding(message: "\(origin) answered the list of types in a form this build cannot read")
        }
        guard let index = entries.firstIndex(where: { $0.object?["id"]?.string == id }),
            var declared = entries[index].object, declared["revision"]?.string != nil
        else { return nil }
        guard let roles = declared["own_roles"]?.array else {
            throw .decoding(message: "\(origin) listed the type \(id) without the roles it declares")
        }
        let place = ["data", String(index)]
        if let rounded = page.rounded.first(where: { $0.starts(with: place) && !Self.workedOut.contains($0[2]) }) {
            throw .decoding(
                message: "the type \(id) holds a number this build cannot keep exactly, at "
                    + rounded.dropFirst(place.count).joined(separator: "."))
        }
        declared["roles"] = roles.isEmpty ? nil : .array(roles)
        for member in Self.workedOut { declared[member] = nil }
        return declared
    }
}

func answer<T>(_ operation: String, _ read: () async throws -> T) async throws(MarfaError) -> T {
    do {
        return try await read()
    } catch let error as MarfaError {
        throw error
    } catch {
        throw .decoding(message: "the server answered \(operation) with a success this build does not read")
    }
}
