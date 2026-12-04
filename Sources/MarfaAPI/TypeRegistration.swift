import Marfa
import MarfaTypes

/// Registers, changes and removes the server's item and edge types.
extension Client {
    /// Registers an item type, and answers it as the server stored it.
    ///
    /// The type's `id` is under the credential's own namespace, such as `app.readinglist.entry`.
    public func register(itemType definition: Components.Schemas.TypeDefinitionInput) async throws
        -> Components.Schemas.RegisteredType
    {
        try await answer("registerType") { try await registerType(body: .json(definition)).created.body.json }
    }

    /// Replaces the definition of the item type `id`, and answers it as the server stored it.
    ///
    /// Set the definition's `revision` to the one the app read, such as ``Marfa/ItemType/revision`` from the working
    /// copy's catalog. A type changed since is refused with ``MarfaError/versionConflict(message:server:)`` and
    /// nothing is written. A definition with no `revision` is refused with the code `missing_required_field`, except
    /// for a type that does not read, which has none.
    public func replace(itemType id: String, with definition: Components.Schemas.TypeDefinitionUpdate) async throws
        -> Components.Schemas.RegisteredType
    {
        try await answer("replaceType") {
            try await replaceType(path: .init(id: id), body: .json(definition)).ok.body.json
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
    public func delete(itemType id: String, force: Bool = false, revision: String?) async throws {
        try await answer("deleteType") {
            _ = try await deleteType(path: .init(id: id), query: .init(force: force ? true : nil, revision: revision))
                .ok
        }
    }

    /// Checks a definition without registering it: the type as the server would store it, the type it would
    /// replace, and the type with what it inherits.
    public func check(itemType definition: Components.Schemas.TypeDefinitionInput) async throws
        -> Components.Schemas.NormalizedType
    {
        try await answer("normalizeType") { try await normalizeType(body: .json(definition)).ok.body.json }
    }

    /// Registers an edge type, or answers the one already registered with the same definition.
    ///
    /// `label` names the from end and `reverseLabel` the to end; a missing `reverseLabel` answers as the `label`.
    public func register(edgeType definition: Components.Schemas.EdgeTypeRegistrationRequest) async throws
        -> Components.Schemas.EdgeType
    {
        try await answer("registerEdgeType") {
            let output = try await registerEdgeType(body: .json(definition))
            if case .created(let created) = output { return try created.body.json }
            return try output.ok.body.json
        }
    }

    /// Every edge type the server holds.
    public func edgeTypes() async throws -> [Components.Schemas.EdgeType] {
        try await answer("listEdgeTypes") { try await listEdgeTypes().ok.body.json.data }
    }

    /// Deletes the edge type `id`.
    ///
    /// With `force`, it is deleted even while edges of it exist; they keep naming it.
    public func delete(edgeType id: String, force: Bool = false) async throws {
        try await answer("deleteEdgeType") {
            _ = try await deleteEdgeType(path: .init(id: id), query: .init(force: force ? true : nil)).ok
        }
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
