#if DEBUG
import Foundation
import MarfaCore

import enum Marfa.DerivedNames

extension InMemoryCore {
    func itemTypes() throws -> [ItemType] {
        state.withLock { state in
            state.resolvedItemTypes().values.sorted { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) }
        }
    }

    func itemType(id: String) throws -> ItemType {
        try state.withLock { state in
            guard let type = state.resolvedItemTypes()[id] else {
                throw Refuse.notFound("type_not_found", "the catalog this copy holds has no type \(id)")
            }
            return type
        }
    }

    func edgeTypes() throws -> [EdgeType] {
        state.withLock { state in
            state.edgeTypes.values.sorted { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) }
        }
    }

    func edgeType(id: String) throws -> EdgeType {
        try state.withLock { state in
            guard let type = state.edgeTypes[id] else {
                throw Refuse.notFound("edge_type_not_found", "the catalog this copy holds has no edge type \(id)")
            }
            return type
        }
    }

    /// The fake has no server, as a real copy opened without one has none.
    func serverCatalog(stop: Stop?) throws -> ServerCatalog {
        throw Refuse.noServer
    }

    func declareTypes(types: [JsonObject]) throws {
        let ids = Set(types.compactMap { Properties.string($0, "id") })
        try state.withLock { state in
            let known = ids.union(state.givenItemTypes.keys)
            var rows: [String: JsonObject] = [:]
            for definition in types {
                let (id, row) = try Declaring.declaration(definition, known: known)
                try Declaring.requireAppType(id)
                rows[id] = row
            }
            let changed = Set(state.declared.keys).union(rows.keys)
            state.declared = rows
            let types = state.resolvedItemTypes()
            for (id, item) in state.items where changed.contains(item.type) {
                state.items[id] = Self.derived(item, types: types)
            }
        }
    }

    func declaredTypes() throws -> [JsonObject] {
        state.withLock { state in
            state.declared.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }.map(\.value)
        }
    }
}

extension InMemoryCore.State {
    /// The types the copy was given, and the ones the app declared, which take
    /// the place of a given type of the same id.
    func resolvedItemTypes() -> [String: ItemType] {
        var types = givenItemTypes
        for id in declared.keys {
            if let type = Declaring.resolve(id, declared: declared, given: givenItemTypes) { types[id] = type }
        }
        return types
    }
}

/// The rules for the types an app declares, as the core holds them to.
enum Declaring {
    private static let shippedRoots = ["core", "system", "marfa"]

    private static let reservedRoots = [
        "app", "audit", "backups", "blobs", "config", "connectors", "content", "core", "edge", "grants", "instance",
        "items", "keys", "marfa", "metadata", "profile", "schema", "sign_ins", "space", "system", "user", "webhooks",
    ]

    private static let fieldTypes = [
        "string", "number", "integer", "boolean", "url", "email", "datetime", "date", "enum", "array", "object",
        "thumbnail", "status",
    ]

    private static let grammar =
        "a type is two or more lowercase dotted segments, each a letter followed by letters, digits, hyphens and "
        + "underscores, at most 128 characters, with exactly three under `app.`, two or more under `common.`, and "
        + "none under a root Marfa reserves for permissions or scopes or under `space`"

    /// A type identifier, or a namespace under `.*`.
    static func isTypePattern(_ name: String) -> Bool {
        func segment(_ part: Substring) -> Bool {
            guard let first = part.first, first.isASCII, first.isLowercase else { return false }
            return part.dropFirst().allSatisfy {
                ($0.isASCII && ($0.isLowercase || $0.isNumber)) || $0 == "-" || $0 == "_"
            }
        }
        guard name.utf8.count <= 128 else { return false }
        if name.hasSuffix(".*") {
            let root = name.dropLast(2)
            return !root.isEmpty && root.split(separator: ".", omittingEmptySubsequences: false).allSatisfy(segment)
        }
        let segments = name.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2, segments.allSatisfy(segment) else { return false }
        switch segments[0] {
        case "app": return segments.count == 3
        case "core", "system", "user", "marfa": return true
        case let root: return !reservedRoots.contains(String(root))
        }
    }

    /// A concrete type identifier: no wildcard.
    static func isTypeIdentifier(_ name: String) -> Bool {
        !name.hasSuffix(".*") && isTypePattern(name)
    }

    /// An app's device declares only `app.*`.
    static func requireAppType(_ id: String) throws {
        guard id.hasPrefix("app.") else {
            throw Refuse.invalid(
                "\(id) is not an app type: an app declares only types under `app.`, such as `app.<app>.<name>`. "
                    + "An owner's own types go under `user.`, and shared types come from a plugin")
        }
    }

    /// A declaration as the core keeps it: the empty `fields` and the
    /// `version` a registration needs filled in where the app left them out.
    static func declaration(_ definition: JsonObject, known: Set<String>) throws -> (String, JsonObject) {
        guard let id = Properties.string(definition, "id") else {
            throw Refuse.invalid("a type to declare names its id")
        }
        guard isTypeIdentifier(id) else {
            throw Refuse.invalid("not a type to declare: \"\(id)\"; \(grammar)")
        }
        guard !shippedRoots.contains(String(id.split(separator: ".")[0])) else {
            throw Refuse.invalid(
                "\(id) is Marfa's, and no type of yours goes under `core.`, `system.` or `marfa.`")
        }
        if let issue = textIssue(definition, id: id) {
            throw Refuse.invalid("\(id) declares text that does not hold: \(issue)")
        }
        if Properties.value(definition, "provenance") != nil {
            throw FakeCopyError.unsupported(call: "declareTypes with provenance in \(id)")
        }
        if Properties.value(definition, "tables") != nil {
            throw FakeCopyError.unsupported(call: "declareTypes with a table in \(id)")
        }
        if Properties.value(definition, "retention_policy") != nil {
            throw FakeCopyError.unsupported(call: "declareTypes with a retention policy in \(id)")
        }
        var row = definition
        switch Properties.value(definition, "fields") {
        case nil:
            row.members.append(JsonMember(key: "fields", value: .object(JsonObject())))
        case .object(let fields)?:
            for member in fields.members {
                guard case .object(let field) = member.value, let kind = Properties.string(field, "type") else {
                    throw Refuse.invalid("\(id) declares \(member.key) with no type")
                }
                guard fieldTypes.contains(kind) else {
                    throw Refuse.invalid(
                        "\(id) declares \(member.key) as \"\(kind)\", which is not a field type: one of "
                            + fieldTypes.joined(separator: ", "))
                }
                if kind == "status" || Properties.value(field, "status_values") != nil
                    || Properties.string(field, "items_type") == "status"
                {
                    throw FakeCopyError.unsupported(call: "declareTypes with a status field or status words in \(id)")
                }
            }
        case .some:
            throw Refuse.invalid("the fields of \(id) are an object by name")
        }
        if Properties.value(row, "version") == nil {
            row.members.append(JsonMember(key: "version", value: .integer(0)))
        }
        if let parent = Properties.string(row, "parent"), parent != id, !known.contains(parent) {
            throw Refuse.invalid(
                "\(id) names the parent \(parent), which is neither a type Marfa ships nor one declared")
        }
        return (id, row)
    }

    /// The first fault in a type's description, guidance and nested descriptions.
    ///
    /// Limits count Unicode code points.
    private static func textIssue(_ definition: JsonObject, id: String) -> String? {
        func tooLong(_ value: JsonValue?, _ limit: Int, _ path: String) -> String? {
            guard case .string(let text)? = value, text.unicodeScalars.count > limit else { return nil }
            return "\(path): a string of at most \(limit) characters"
        }
        switch Properties.value(definition, "description") {
        case nil, .string?: break
        case .some: return "description: a string, or nothing"
        }
        if let issue = tooLong(Properties.value(definition, "description"), 200, "description") { return issue }
        switch Properties.value(definition, "guidance") {
        case nil: break
        case .string(let guidance)?:
            if !guidance.isEmpty, id.split(separator: ".").first == "app" {
                return "guidance: no guidance on a type an app owns"
            }
            if let issue = tooLong(.string(guidance), 1_000, "guidance") { return issue }
        case .some: return "guidance: a string of Markdown, or nothing"
        }
        guard case .object(let fields)? = Properties.value(definition, "fields") else { return nil }
        for member in fields.members {
            guard case .object(let field) = member.value else { continue }
            let path = "fields.\(member.key)"
            if let issue = tooLong(Properties.value(field, "description"), 300, "\(path).description") { return issue }
            if case .object(let entries)? = Properties.value(field, "items_fields") {
                for entry in entries.members {
                    guard case .object(let held) = entry.value else { continue }
                    let at = "\(path).items_fields.\(entry.key).description"
                    if let issue = tooLong(Properties.value(held, "description"), 300, at) { return issue }
                }
            }
            if case .array(let words)? = Properties.value(field, "status_values") {
                for (index, word) in words.enumerated() {
                    guard case .object(let held) = word else { continue }
                    let at = "\(path).status_values.\(index).description"
                    if let issue = tooLong(Properties.value(held, "description"), 120, at) { return issue }
                }
            }
        }
        return nil
    }

    /// The definition with every label filled, as `GET /types/{id}` answers it: a field, or a member of its entries,
    /// that names none takes the one its name makes.
    private static func labeled(_ definition: JsonObject, name: String) -> JsonObject {
        func filled(_ object: JsonObject, _ name: String) -> JsonObject {
            guard Properties.string(object, "label") == nil else { return object }
            var object = object
            object.members.append(JsonMember(key: "label", value: .string(DerivedNames.label(fromName: name))))
            return object
        }
        var definition = filled(definition, name)
        if let at = definition.members.firstIndex(where: { $0.key == "items_fields" }),
            case .object(var entries) = definition.members[at].value
        {
            for index in entries.members.indices {
                if case .object(let entry) = entries.members[index].value {
                    entries.members[index].value = .object(filled(entry, entries.members[index].key))
                }
            }
            definition.members[at].value = .object(entries)
        }
        return definition
    }

    /// A declared type with the fields it inherits, as `GET /types/{id}` would answer it.
    ///
    /// Each display hint is the nearest one a type in its chain sets. The fake holds no owner's icon: that choice
    /// lives on a server.
    static func resolve(
        _ id: String, declared: [String: JsonObject], given: [String: ItemType], depth: Int = 0
    ) -> ItemType? {
        guard depth < 64 else { return nil }
        guard let row = declared[id] else { return given[id] }
        let parent = Properties.string(row, "parent").flatMap { $0 == id ? nil : $0 }
        let inherited = parent.flatMap { resolve($0, declared: declared, given: given, depth: depth + 1) }
        var fields = Dictionary(uniqueKeysWithValues: (inherited?.fields ?? []).map { (Array($0.name.utf8), $0) })
        for member in Properties.object(row, "fields")?.members ?? [] {
            guard case .object(let definition) = member.value else { continue }
            var required = false
            if case .bool(true)? = Properties.value(definition, "required") { required = true }
            let labeled = Self.labeled(definition, name: member.key)
            fields[Array(member.key.utf8)] = TypeField(
                name: member.key, fieldType: Properties.string(definition, "type") ?? "", required: required,
                label: Properties.string(definition, "label") ?? DerivedNames.label(fromName: member.key),
                description: Properties.string(definition, "description"), declaredBy: id, definition: labeled)
        }
        let hints = Properties.object(row, "display_hints")
        var version: Int64 = 0
        switch Properties.value(row, "version") {
        case .integer(let integer)?: version = integer
        case .number(let number)?: version = Int64(exactly: number.rounded(.towardZero)) ?? 0
        default: break
        }
        let label = Properties.string(row, "label")
        let plural = Properties.string(row, "plural").flatMap { $0.isEmpty ? nil : $0 }
        return ItemType(
            id: id, label: label,
            plural: plural
                ?? DerivedNames.plural(
                    fromLabel: label.flatMap { $0.isEmpty ? nil : $0 } ?? DerivedNames.label(fromID: id)),
            description: Properties.string(row, "description"),
            parent: parent, version: version, revision: nil,
            fields: fields.values.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) },
            tables: inherited?.tables ?? JsonObject(members: []),
            titleField: hints.flatMap { Properties.string($0, "title_field") } ?? inherited?.titleField,
            bodyField: hints.flatMap { Properties.string($0, "body_field") } ?? inherited?.bodyField,
            nameFromBody: hints.flatMap { Properties.bool($0, "name_from_body") } ?? inherited?.nameFromBody ?? true,
            icon: hints.flatMap { Properties.string($0, "icon") } ?? inherited?.icon,
            linkField: Properties.string(row, "link_field"), roles: Properties.strings(row, "roles"),
            feedDays: inherited?.feedDays, origin: .registered, plugin: nil,
            creatable: !(id.hasPrefix("system.") || id.hasPrefix("app."))
                && Properties.bool(row, "creatable") != false)
    }
}
#endif
