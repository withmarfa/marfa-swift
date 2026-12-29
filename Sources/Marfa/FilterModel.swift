import Foundation
internal import MarfaCore

/// A listing's `filter`, as typed values: conditions and groups joined by `all` or `any`.
///
/// The core writes and reads the grammar, so an app quotes nothing and parses no saved filter. Put the text
/// ``encoded()`` gives in a `filter` field, such as ``ListFilters/filter``, and read a saved one back with
/// ``init(decoding:)``. The `filter` fields stay text so that reading one never fails for a filter this build cannot
/// parse. A group holds conditions only: ``encoded()`` refuses a group inside a group.
public struct FilterExpression: Sendable, Hashable {
    public var join: FilterJoin
    public var conditions: [FilterNode]

    public init(join: FilterJoin = .all, conditions: [FilterNode]) {
        self.join = join
        self.conditions = conditions
    }

    /// The expression a filter text holds.
    ///
    /// Throws `validation` with the server's code and message for a text the server refuses, such as a group inside a
    /// group or a null in an ``FilterOperator/in`` list. An expression or group of one node reads back with the join
    /// ``FilterJoin/all``, whichever join wrote it.
    public init(decoding text: String) throws {
        self.init(try translated { try MarfaCore.decodeFilter(text: text) })
    }

    /// The expression's text in the listing grammar.
    ///
    /// Throws `validation` with the server's code and message where the server would refuse the text, such as a group
    /// inside a group, an ``FilterOperator/in`` list of no value or more than 50, or text over 2,048 UTF-16 code
    /// units.
    public func encoded() throws -> String {
        try translated { try MarfaCore.encodeFilter(expression: core) }
    }

    package var holdsRelativeDate: Bool {
        conditions.contains { node in
            switch node {
            case .condition(let condition): condition.value?.holdsRelativeDate == true
            case .group(let group): group.holdsRelativeDate
            }
        }
    }

    init(_ core: MarfaCore.FilterExpression) {
        self.init(join: FilterJoin(core.join), conditions: core.conditions.map(FilterNode.init))
    }

    var core: MarfaCore.FilterExpression {
        MarfaCore.FilterExpression(join: join.core, conditions: conditions.map(\.core))
    }
}

/// One entry of a ``FilterExpression``: a condition, or conditions in parentheses joined as the group says.
public enum FilterNode: Sendable, Hashable {
    case condition(FilterCondition)
    /// A group holds conditions only.
    case group(FilterExpression)

    init(_ core: MarfaCore.FilterNode) {
        switch core {
        case .condition(let condition): self = .condition(FilterCondition(condition))
        case .group(let group): self = .group(FilterExpression(group))
        }
    }

    var core: MarfaCore.FilterNode {
        switch self {
        case .condition(let condition): .condition(condition: condition.core)
        case .group(let group): .group(group: group.core)
        }
    }
}

/// How the nodes of a ``FilterExpression`` combine.
public enum FilterJoin: Sendable, Hashable, CaseIterable {
    /// Every node holds.
    case all
    /// At least one node holds.
    case any

    init(_ core: MarfaCore.FilterJoin) {
        switch core {
        case .all: self = .all
        case .any: self = .any
        }
    }

    var core: MarfaCore.FilterJoin {
        switch self {
        case .all: .all
        case .any: .any
        }
    }
}

/// One condition: a field, an operator and a value.
public struct FilterCondition: Sendable, Hashable {
    public var field: FilterField
    public var `operator`: FilterOperator
    /// `nil` exactly where the operator takes none, and a ``FilterValue/list(_:)`` exactly with ``FilterOperator/in``.
    public var value: FilterValue?

    public init(field: FilterField, operator: FilterOperator, value: FilterValue? = nil) {
        self.field = field
        self.operator = `operator`
        self.value = value
    }

    init(_ core: MarfaCore.FilterCondition) {
        self.init(
            field: FilterField(core.field), operator: FilterOperator(core.operator),
            value: core.value.map(FilterValue.init))
    }

    var core: MarfaCore.FilterCondition {
        MarfaCore.FilterCondition(field: field.core, operator: `operator`.core, value: value?.core)
    }
}

/// What a condition tests.
public enum FilterField: Sendable, Hashable {
    case system(SystemField)
    case property(String)
    /// A member of the objects in the list that a property holds.
    case member(field: String, member: String)
    case tags
    case statusGroup
    /// Whether the item is a part of a host outside the bin.
    case part
    case edge(type: String, direction: EdgeDirection)

    /// The operators the grammar takes on this field.
    public var operators: [FilterOperator] {
        MarfaCore.filterOperators(field: core).map(FilterOperator.init)
    }

    init(_ core: MarfaCore.FilterField) {
        switch core {
        case .system(let name): self = .system(SystemField(name))
        case .property(let name): self = .property(name)
        case .member(let field, let member): self = .member(field: field, member: member)
        case .tags: self = .tags
        case .statusGroup: self = .statusGroup
        case .part: self = .part
        case .edge(let edgeType, let direction): self = .edge(type: edgeType, direction: EdgeDirection(direction))
        }
    }

    var core: MarfaCore.FilterField {
        switch self {
        case .system(let name): .system(name: name.core)
        case .property(let name): .property(name: name)
        case .member(let field, let member): .member(field: field, member: member)
        case .tags: .tags
        case .statusGroup: .statusGroup
        case .part: .part
        case .edge(let type, let direction): .edge(edgeType: type, direction: direction.core)
        }
    }
}

/// A field every item has.
public enum SystemField: Sendable, Hashable, CaseIterable {
    case state
    case type
    case source
    case occurredAt
    case createdAt
    case updatedAt
    case tier
    case version
    case id
    case sourceId

    init(_ core: MarfaCore.SystemField) {
        switch core {
        case .state: self = .state
        case .type: self = .type
        case .source: self = .source
        case .occurredAt: self = .occurredAt
        case .createdAt: self = .createdAt
        case .updatedAt: self = .updatedAt
        case .tier: self = .tier
        case .version: self = .version
        case .id: self = .id
        case .sourceId: self = .sourceId
        }
    }

    var core: MarfaCore.SystemField {
        switch self {
        case .state: .state
        case .type: .type
        case .source: .source
        case .occurredAt: .occurredAt
        case .createdAt: .createdAt
        case .updatedAt: .updatedAt
        case .tier: .tier
        case .version: .version
        case .id: .id
        case .sourceId: .sourceId
        }
    }
}

/// Which end of an edge the filtered item stands at.
public enum EdgeDirection: Sendable, Hashable, CaseIterable {
    case outbound
    case backref

    init(_ core: MarfaCore.EdgeDirection) {
        switch core {
        case .outbound: self = .outbound
        case .backref: self = .backref
        }
    }

    var core: MarfaCore.EdgeDirection {
        switch self {
        case .outbound: .outbound
        case .backref: .backref
        }
    }
}

public enum FilterOperator: Sendable, Hashable, CaseIterable {
    case eq
    case neq
    case gt
    case gte
    case lt
    case lte
    case contains
    case startsWith
    /// Takes a ``FilterValue/list(_:)`` of 1 to 50 values, and selects what ``FilterOperator/eq`` on each value
    /// selects, or ``FilterOperator/contains`` on each for ``FilterField/tags``, joined by `any`.
    case `in`
    case exists
    case notExists

    init(_ core: MarfaCore.FilterOperator) {
        switch core {
        case .eq: self = .eq
        case .neq: self = .neq
        case .gt: self = .gt
        case .gte: self = .gte
        case .lt: self = .lt
        case .lte: self = .lte
        case .contains: self = .contains
        case .startsWith: self = .startsWith
        case .in: self = .in
        case .exists: self = .exists
        case .notExists: self = .notExists
        }
    }

    var core: MarfaCore.FilterOperator {
        switch self {
        case .eq: .eq
        case .neq: .neq
        case .gt: .gt
        case .gte: .gte
        case .lt: .lt
        case .lte: .lte
        case .contains: .contains
        case .startsWith: .startsWith
        case .in: .in
        case .exists: .exists
        case .notExists: .notExists
        }
    }
}

public enum FilterValue: Sendable, Hashable {
    case text(String)
    case number(Double)
    case bool(Bool)
    /// A whole day, week, month or year counted from the reader's today, `offset` units on, from -9999 to 9999.
    ///
    /// `.relative(unit: .day, offset: -7)` is the day a week ago. ``ListFilters/timeZone`` says whose today it is. The
    /// filter of a folder or of a table's rows refuses one.
    case relative(unit: DateBucket, offset: Int = 0)
    /// The values of an ``FilterOperator/in`` condition, each text, number, boolean or relative date, never a list.
    case list([FilterValue])

    init(_ core: MarfaCore.FilterValue) {
        switch core {
        case .text(let value): self = .text(value)
        case .number(let value): self = .number(value)
        case .bool(let value): self = .bool(value)
        case .relative(let unit, let offset): self = .relative(unit: DateBucket(unit), offset: Int(offset))
        case .list(let values): self = .list(values.map(FilterValue.init))
        }
    }

    var core: MarfaCore.FilterValue {
        switch self {
        case .text(let value): .text(value: value)
        case .number(let value): .number(value: value)
        case .bool(let value): .bool(value: value)
        case .relative(let unit, let offset): .relative(unit: unit.core, offset: Int32(clamping: offset))
        case .list(let values): .list(values: values.map(\.core))
        }
    }

    fileprivate var holdsRelativeDate: Bool {
        switch self {
        case .relative: true
        case .list(let values): values.contains(where: \.holdsRelativeDate)
        case .text, .number, .bool: false
        }
    }
}
