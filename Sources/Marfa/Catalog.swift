import Foundation
internal import MarfaCore

/// The item type and edge type definitions the copy holds, custom types included.
///
/// Every read answers from the store alone, with no request, so a copy
/// answers offline and a reader answers as the writer does. A hydration
/// replaces both catalogs with the server's; a catch-up, and a held
/// `changes()` stream each time it opens, read them again. Each time one of
/// those changes either catalog, `Status.catalogVersion` moves, and a held
/// stream is told `.refreshed(.catalog)`, or `.refreshed(.hydrated)` for a
/// hydration, which replaces the catalogs with everything else.
///
/// Before its first hydration, a copy holds Marfa's built-in catalog and the
/// app's declared item types. An id the catalog does not hold throws `notFound`,
/// with the code `type_not_found` or `edge_type_not_found`.
public struct Catalog: Sendable {
    let holder: CoreHolder

    /// By id.
    public func itemTypes() async throws -> [ItemType] {
        try await holder.run { core in try core.itemTypes().map(ItemType.init) }
    }

    public func itemType(_ id: String) async throws -> ItemType {
        try await holder.run { core in ItemType(try core.itemType(id: id)) }
    }

    /// By id.
    public func edgeTypes() async throws -> [EdgeType] {
        try await holder.run { core in try core.edgeTypes().map(EdgeType.init) }
    }

    public func edgeType(_ id: String) async throws -> EdgeType {
        try await holder.run { core in EdgeType(try core.edgeType(id: id)) }
    }

    /// The server's item types and edge types, read from it now.
    ///
    /// An app can offer a choice of types before a first hydration. Nothing in the copy changes, and the other reads here keep answering from the store.
    ///
    /// Throws `noServer` for a copy opened without a server, and `network` when the server cannot be reached.
    /// Canceling the task ends the request with `canceled`.
    public func fromServer() async throws -> ServerCatalog {
        try await holder.runUntilCanceled { core, stop in
            ServerCatalog(try core.serverCatalog(stop: stop))
        }
    }
}

/// What the server holds, as ``Catalog/fromServer()`` reads it.
public struct ServerCatalog: Sendable, Hashable {
    /// By id.
    public let itemTypes: [ItemType]
    /// By id.
    public let edgeTypes: [EdgeType]

    /// For an app's previews and tests.
    public init(itemTypes: [ItemType] = [], edgeTypes: [EdgeType] = []) {
        self.itemTypes = itemTypes
        self.edgeTypes = edgeTypes
    }

    init(_ core: MarfaCore.ServerCatalog) {
        self.init(itemTypes: core.itemTypes.map(ItemType.init), edgeTypes: core.edgeTypes.map(EdgeType.init))
    }
}

/// An item type, read as the server's `GET /types/{id}` answers it.
public struct ItemType: Sendable, Hashable, Identifiable {
    public let id: String
    /// Where this type came from, independent of its parent.
    public let origin: TypeOrigin
    /// The plugin that installed this type, including after the plugin is removed.
    public let plugin: TypePlugin?
    public let label: String?
    /// The name an app shows for more than one item of the type, such as `People`: the type's own, else one made
    /// from its label.
    public let plural: String
    public let description: String?
    public let parent: String?
    public let version: Int64
    /// By name, with the fields it inherits; a field declared again nearer
    /// this type takes the place of the one above it.
    public let fields: [TypeField]
    /// Each table the type declares or inherits, by name, as the core reads them.
    ///
    /// Each value is the table's definition; where no type in the chain labels the table, the core makes a label
    /// from its name.
    ///
    /// Empty when the type declares and inherits no table.
    public let tables: JSONObject
    /// Each display hint comes from the nearest type that sets it: a subtype
    /// naming only its body keeps its parent's title field.
    public let titleField: String?
    public let bodyField: String?
    /// Whether an item with no title is named by the first line of its body; `false` where the body is not a name,
    /// such as a highlight's passage. `true` where no type in the chain says.
    public let nameFromBody: Bool
    /// The Iconify ID of the icon that stands for the type, `<set>:<name>`
    /// such as `lucide:book-open` or `simple-icons:github`; `nil` when no
    /// type in its chain sets one.
    ///
    /// The core has resolved it: the owner's own choice for this type or the
    /// nearest type that has one, else the nearest author's. A server newer
    /// than the SDK can send an ID the SDK does not know; `MarfaIcons` draws
    /// a fallback for it.
    public let icon: String?
    /// The field holding each row's own id at the vendor that writes rows of
    /// exactly this type.
    public let linkField: String?
    public let roles: [String]
    /// Whether the type declares or inherits a table, so an item of it can hold rows.
    public var holdsTable: Bool { !tables.members.isEmpty }
    /// The name of each table the type declares or inherits, in the order of ``tables``.
    public var tableNames: [String] { tables.members.map(\.key) }
    /// The name of the type's `status` field, or `nil` for a type with none.
    ///
    /// A type has at most one.
    public let statusField: String?
    /// The words the status field takes, each with its group, in order.
    ///
    /// The core has resolved them: a subtype holds the words of its ancestors first and its own after, so every word
    /// an item of this type can hold is here. Empty for a type with no status field.
    public let statusWords: [StatusWord]
    /// How many whole days the type's feed items stay in the feed, counted from when each was created, or `nil`
    /// where the type's feed items are kept.
    ///
    /// The core has resolved it, so a subtype that sets none holds its ancestors'. Once more days than this have
    /// passed, Marfa moves a feed item to the bin. Library items never expire.
    public let feedDays: Int?
    /// Whether a person can create an item of this type, so an app's New item menu offers only types where this is
    /// `true`.
    ///
    /// `false` for a `system.*` type, for an `app.*` type, and for a type that only read-only connectors write. A type
    /// a two-way connector carries back to its service stays `true`. A server that does not say reads as `true`,
    /// except for the hidden types. It says nothing of what the caller may write.
    public let creatable: Bool

    /// For an app's previews and tests.
    public init(
        id: String, label: String? = nil, plural: String? = nil, description: String? = nil, parent: String? = nil,
        version: Int64 = 0, fields: [TypeField] = [], tables: JSONObject = [:], titleField: String? = nil,
        bodyField: String? = nil,
        nameFromBody: Bool = true, icon: String? = nil,
        linkField: String? = nil, roles: [String] = [], feedDays: Int? = nil,
        origin: TypeOrigin = .unknown, plugin: TypePlugin? = nil, creatable: Bool = true
    ) {
        // An empty label or plural names nothing, as the core reads one.
        let label = label.flatMap { $0.isEmpty ? nil : $0 }
        self.id = id
        self.origin = origin == .plugin && plugin == nil ? .unknown : origin
        self.plugin = origin == .plugin ? plugin : nil
        self.label = label
        self.plural =
            plural.flatMap { $0.isEmpty ? nil : $0 }
            ?? DerivedNames.plural(fromLabel: label ?? DerivedNames.label(fromID: id))
        self.description = description
        self.parent = parent
        self.version = version
        self.fields = fields
        self.tables = tables
        self.titleField = titleField
        self.bodyField = bodyField
        self.nameFromBody = nameFromBody
        self.icon = icon
        self.linkField = linkField
        self.roles = roles
        self.feedDays = feedDays
        self.creatable = creatable
        let status = fields.first { $0.type == "status" }
        statusField = status?.name
        statusWords = status.map { StatusWord.words(in: $0.definition) } ?? []
    }

    init(_ core: MarfaCore.ItemType) {
        self.init(
            id: core.id, label: core.label, plural: core.plural, description: core.description,
            parent: core.parent, version: core.version, fields: core.fields.map(TypeField.init),
            tables: JSONObject(core.tables), titleField: core.titleField,
            bodyField: core.bodyField, nameFromBody: core.nameFromBody, icon: core.icon, linkField: core.linkField,
            roles: core.roles, feedDays: core.feedDays.map(Int.init), origin: TypeOrigin(core.origin),
            plugin: core.plugin.map { TypePlugin(name: $0.name, version: $0.version) }, creatable: core.creatable)
    }
}

public enum TypeOrigin: Sendable, Hashable, CaseIterable {
    case platform
    case registered
    case plugin
    case unknown

    init(_ core: MarfaCore.TypeOrigin) {
        switch core {
        case .platform: self = .platform
        case .registered: self = .registered
        case .plugin: self = .plugin
        case .unknown: self = .unknown
        }
    }
}

public struct TypePlugin: Sendable, Hashable {
    public let name: String
    public let version: String

    public init(name: String, version: String) {
        self.name = name
        self.version = version
    }
}

/// A field of an item type, or a property of an edge type.
public struct TypeField: Sendable, Hashable, Identifiable {
    public let name: String
    /// The name an app shows for the field: the nearest one its type's chain names, else one made from its name, such
    /// as `Due At` for `due_at`.
    public let label: String
    /// The field's own type, such as `string` or `thumbnail`.
    public let type: String
    public let required: Bool
    public let description: String?
    /// The type that declares it: the type itself, or the nearest one it
    /// inherits the field from.
    public let declaredBy: String
    /// The definition whole, as the server holds it.
    public let definition: JSONObject

    public var id: String { name }

    /// For an app's previews and tests.
    public init(
        name: String, label: String? = nil, type: String, required: Bool = false, description: String? = nil,
        declaredBy: String, definition: JSONObject = [:]
    ) {
        self.name = name
        self.label = label ?? DerivedNames.label(fromName: name)
        self.type = type
        self.required = required
        self.description = description
        self.declaredBy = declaredBy
        self.definition = definition
    }

    init(_ core: MarfaCore.TypeField) {
        self.init(
            name: core.name, label: core.label, type: core.fieldType, required: core.required,
            description: core.description,
            declaredBy: core.declaredBy, definition: JSONObject(core.definition))
    }
}

/// Where a folder writes an edge: in its from item's file, in its to
/// item's file under the edge type's reverse name, or in none.
public enum EdgeWrittenFrom: Sendable, Hashable, CaseIterable {
    case from
    case to
    /// No file writes the edge, as for a file's placement in a folder.
    case none

    init(_ core: MarfaCore.EdgeWrittenFrom) {
        switch core {
        case .from: self = .from
        case .to: self = .to
        case .none: self = .none
        }
    }
}

/// An edge type, read as the server's `GET /edge-types` lists it.
public struct EdgeType: Sendable, Hashable, Identifiable {
    public let id: String
    /// The name shown on the from end.
    ///
    /// The server derives one from the id for a type registered with none.
    public let label: String
    /// The name shown on the to end.
    ///
    /// It is the ``label`` for a two-way relation, which has no reverse label of its own.
    public let reverseLabel: String
    public let description: String?
    /// `one-to-one`, `one-to-many`, `many-to-one` or `many-to-many`, from
    /// from end to to end.
    public let cardinality: String
    /// The name the edge goes by read from its to end.
    public let reverseName: String?
    public let writtenFrom: EdgeWrittenFrom
    public let fromTypeConstraints: [String]
    public let toTypeConstraints: [String]
    /// `cascade`, `orphan` or `block`.
    public let cascadeOnDelete: String
    /// By name.
    public let properties: [TypeField]
    /// Whether Marfa ships it, rather than the instance registering it.
    public let shipped: Bool
    /// Whether the server refuses an edge of this type that closes a cycle through other edges of the type.
    public let acyclic: Bool
    /// Whether the server refuses a from end its own to constraints admit.
    public let flat: Bool

    /// For an app's previews and tests; `reverseLabel` is `label` where it is `nil`, as the server answers it.
    public init(
        id: String, label: String, reverseLabel: String? = nil, description: String? = nil, cardinality: String,
        reverseName: String? = nil, writtenFrom: EdgeWrittenFrom = .from, fromTypeConstraints: [String] = ["*"],
        toTypeConstraints: [String] = ["*"], cascadeOnDelete: String = "orphan", properties: [TypeField] = [],
        shipped: Bool = false, acyclic: Bool = false, flat: Bool = false
    ) {
        self.id = id
        self.label = label
        self.reverseLabel = reverseLabel ?? label
        self.description = description
        self.cardinality = cardinality
        self.reverseName = reverseName
        self.writtenFrom = writtenFrom
        self.fromTypeConstraints = fromTypeConstraints
        self.toTypeConstraints = toTypeConstraints
        self.cascadeOnDelete = cascadeOnDelete
        self.properties = properties
        self.shipped = shipped
        self.acyclic = acyclic
        self.flat = flat
    }

    init(_ core: MarfaCore.EdgeType) {
        self.init(
            id: core.id, label: core.label, reverseLabel: core.reverseLabel, description: core.description,
            cardinality: core.cardinality, reverseName: core.reverseName,
            writtenFrom: EdgeWrittenFrom(core.writtenFrom),
            fromTypeConstraints: core.fromTypeConstraints, toTypeConstraints: core.toTypeConstraints,
            cascadeOnDelete: core.cascadeOnDelete, properties: core.properties.map(TypeField.init),
            shipped: core.shipped, acyclic: core.acyclic, flat: core.flat)
    }
}

/// The names the core gives a type or a field that names none, which an app's previews and the fake working copy
/// need to answer as the core does.
package enum DerivedNames {
    /// The last segment of a type's id, each hyphen and underscore made a space and each word capitalized.
    package static func label(fromID id: String) -> String {
        label(fromName: String(id.split(separator: ".", omittingEmptySubsequences: false).last ?? ""))
    }

    /// Each hyphen and underscore made a space and the first character at the start or after a space capitalized,
    /// so `due_at` becomes `Due At`.
    package static func label(fromName name: String) -> String {
        var label = ""
        var wordStart = true
        for character in name {
            let spaced: Character = character == "-" || character == "_" ? " " : character
            label += wordStart ? spaced.uppercased() : String(spaced)
            wordStart = spaced == " "
        }
        return label
    }

    /// The regular English plural on lowercase letters: a consonant and `y` become `ies`, an ending of `s`, `x`, `z`,
    /// `ch` or `sh` takes `es`, and any other label takes `s`.
    package static func plural(fromLabel label: String) -> String {
        let characters = Array(label)
        if characters.count >= 2, characters[characters.count - 1] == "y",
            let before = characters.dropLast().last, before.isASCII, before.isLowercase,
            !"aeiou".contains(before)
        {
            return String(label.dropLast()) + "ies"
        }
        if ["s", "x", "z", "ch", "sh"].contains(where: label.hasSuffix) { return label + "es" }
        return label + "s"
    }
}
