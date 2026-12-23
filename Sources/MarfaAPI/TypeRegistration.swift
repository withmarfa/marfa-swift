import Foundation
import Marfa
import MarfaTypes

/// Registers, changes and removes the server's item types.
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
    /// Set the definition's `revision` to the one ``Server/definition(ofItemType:timeout:)`` read. A type changed
    /// since is refused with ``MarfaError/versionConflict(message:server:)`` and nothing is written. A definition
    /// with no `revision` is refused with the code `missing_required_field`, except for a type that does not read,
    /// which has none.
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
}

extension Server {
    /// Reads the definition the item type `id` declares, with its `revision`, as ``Client/replace(itemType:with:)``
    /// takes it.
    ///
    /// Nothing the type inherits is in the answer. A type this build cannot hold whole, such as one with a member a
    /// newer server added, throws ``MarfaError/decoding(message:)``, because replacing it would delete that member. A
    /// type that does not exist is refused with `type_not_found`, and one whose parent chain does not resolve with
    /// `type_chain_unresolvable`.
    public func definition(ofItemType id: String, timeout: Duration = Server.defaultTimeout) async throws(MarfaError)
        -> Components.Schemas.TypeDefinitionUpdate
    {
        if let listed = try await listedDefinition(of: id, timeout: timeout) {
            return try replacement(from: listed, of: id)
        }
        _ = try await send("GET", "/types/\(Server.segment(id))", timeout: timeout)
        guard let listed = try await listedDefinition(of: id, timeout: timeout) else {
            throw .decoding(
                message: "\(origin) reads the type \(id) but lists no revision for it, so it cannot be replaced")
        }
        return try replacement(from: listed, of: id)
    }

    private func listedDefinition(of id: String, timeout: Duration) async throws(MarfaError) -> JSONObject? {
        let data = try await send("GET", "/types", timeout: timeout)
        let page: JSONValue
        do {
            page = try JSONValue(json: String(decoding: data, as: UTF8.self))
        } catch {
            throw .decoding(message: "\(origin) answered the list of types in a form this build cannot read")
        }
        let entry = page.object?["data"]?.array?.lazy.compactMap(\.object).first { $0["id"]?.string == id }
        return entry?["revision"]?.string == nil ? nil : entry
    }

    private func replacement(from listed: JSONObject, of id: String) throws(MarfaError)
        -> Components.Schemas.TypeDefinitionUpdate
    {
        var declared = listed
        for derived in ["own_roles", "conflicts", "creatable", "provenance", "ancestor_guidance"] {
            declared[derived] = nil
        }
        let roles = listed["own_roles"]
        guard roles?.array?.allSatisfy({ $0.string != nil }) == true else {
            throw .decoding(message: "\(origin) listed the type \(id) without the roles it declares")
        }
        declared["roles"] = roles?.array?.isEmpty == false ? roles : nil
        let held = JSONValue.object(declared)
        let refusal = MarfaError.decoding(
            message:
                "this build cannot hold all of the type \(id) that \(origin) lists, so it is not safe to change here")
        let update: Components.Schemas.TypeDefinitionUpdate
        let kept: JSONValue
        do {
            update = try JSONDecoder().decode(
                Components.Schemas.TypeDefinitionUpdate.self, from: Data(held.json().utf8))
            kept = try JSONValue(json: String(decoding: JSONEncoder().encode(update), as: UTF8.self))
        } catch {
            throw refusal
        }
        guard held.holds(kept) else { throw refusal }
        return update
    }
}

extension JSONValue {
    func holds(_ other: JSONValue) -> Bool {
        switch (self, other) {
        case (.null, .null): true
        case (.bool(let left), .bool(let right)): left == right
        case (.string(let left), .string(let right)): left == right
        case (.integer(let left), .integer(let right)): left == right
        case (.number(let left), .number(let right)): left == right
        case (.integer(let whole), .number(let fraction)), (.number(let fraction), .integer(let whole)):
            Double(whole) == fraction
        case (.array(let left), .array(let right)):
            left.count == right.count && zip(left, right).allSatisfy { $0.holds($1) }
        case (.object(let left), .object(let right)):
            left.count == right.count && left.allSatisfy { right[$0.key]?.holds($0.value) == true }
        default: false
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
