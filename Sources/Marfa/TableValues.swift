internal import MarfaCore

/// Where a held table stands.
public enum TableState: Sendable, Hashable {
    /// Held, with no row read yet.
    case owed
    case filling
    /// Held whole, so reads and writes are answered from the copy.
    case whole
    /// Past the cap on rows a copy holds, so its reads go to the server.
    case online

    init(_ core: MarfaCore.TableState) {
        switch core {
        case .owed: self = .owed
        case .filling: self = .filling
        case .whole: self = .whole
        case .online: self = .online
        }
    }
}

/// What one pass over the tables not yet whole did.
public struct TableFill: Sendable, Hashable {
    /// Tables the pass left whole.
    public var whole: UInt64
    /// Tables past the cap, whose reads go to the server.
    public var online: UInt64
    /// Tables left still to fill, the failed ones among them.
    public var unfilled: UInt64
    public var pages: UInt64
    public var rows: UInt64
    /// Tables whose fill failed, each left to the next pass.
    public var failed: UInt64
    /// Why the last of them failed.
    public var failure: String?

    public init(
        whole: UInt64 = 0, online: UInt64 = 0, unfilled: UInt64 = 0, pages: UInt64 = 0, rows: UInt64 = 0,
        failed: UInt64 = 0, failure: String? = nil
    ) {
        self.whole = whole
        self.online = online
        self.unfilled = unfilled
        self.pages = pages
        self.rows = rows
        self.failed = failed
        self.failure = failure
    }

    /// Whether the pass read rows or settled a table, so a view of the tables should read them again.
    var changedTables: Bool { rows > 0 || whole > 0 || online > 0 }

    init(_ core: MarfaCore.TableFill) {
        self.init(
            whole: core.whole, online: core.online, unfilled: core.unfilled, pages: core.pages, rows: core.rows,
            failed: core.failed, failure: core.failure)
    }

    var core: MarfaCore.TableFill {
        MarfaCore.TableFill(
            whole: whole, online: online, unfilled: unfilled, pages: pages, rows: rows, failed: failed,
            failure: failure)
    }
}

/// What ``Tables/hold(_:ofType:)`` did.
public struct TableHold: Sendable, Hashable {
    public var type: String
    public var table: String
    /// Whether the copy already held this choice.
    public var wasHeld: Bool
    /// What the fill that followed did; `nil` where the table was left owed instead.
    public var fill: TableFill?

    public init(type: String, table: String, wasHeld: Bool, fill: TableFill? = nil) {
        self.type = type
        self.table = table
        self.wasHeld = wasHeld
        self.fill = fill
    }

    init(_ core: MarfaCore.TableHold) {
        self.init(type: core.type, table: core.table, wasHeld: core.wasHeld, fill: core.fill.map(TableFill.init))
    }
}

/// A type and the table of it that the copy holds.
public struct TableChoice: Sendable, Hashable {
    /// The type, or the pattern of types, the choice was made by.
    public var type: String
    public var table: String

    public init(type: String, table: String) {
        self.type = type
        self.table = table
    }

    init(_ core: MarfaCore.TableChoice) {
        self.init(type: core.type, table: core.table)
    }
}

/// One table of one item that the copy holds.
public struct HeldTable: Sendable, Hashable {
    public var itemId: String
    public var table: String
    public var state: TableState
    public var rows: UInt64

    public init(itemId: String, table: String, state: TableState, rows: UInt64) {
        self.itemId = itemId
        self.table = table
        self.state = state
        self.rows = rows
    }

    init(_ core: MarfaCore.HeldTable) {
        self.init(itemId: core.itemId, table: core.table, state: TableState(core.state), rows: core.rows)
    }
}

/// The tables the copy holds, and the choices that name them.
public struct HeldTables: Sendable, Hashable {
    public var choices: [TableChoice]
    public var tables: [HeldTable]

    public init(choices: [TableChoice] = [], tables: [HeldTable] = []) {
        self.choices = choices
        self.tables = tables
    }

    init(_ core: MarfaCore.HeldTables) {
        self.init(choices: core.choices.map(TableChoice.init), tables: core.tables.map(HeldTable.init))
    }
}

/// What a read of a table's rows sorts by.
public enum TableSort: Sendable, Hashable {
    case id
    case updatedAt
    case column(String)

    var text: String {
        switch self {
        case .id: "id"
        case .updatedAt: "updated_at"
        case .column(let name): "values.\(name)"
        }
    }
}

/// A read of a table's rows: which, in what order and how many.
public struct RowsQuery: Sendable, Hashable {
    /// How many rows at most, 1 through 1000; the server's own default where `nil`.
    public var limit: Int?
    /// The `nextCursor` of the page before; `nil` for the first page.
    public var cursor: String?
    /// An expression in the item filter grammar, where `values.<column>` names a column and `id` and `updated_at`
    /// are the row's own.
    public var filter: String?
    /// The table's own order where `nil`: its declared `order` column, or `id`.
    public var sort: TableSort?
    public var direction: SortDirection?
    /// The columns each row answers: its `values` and `withheld` hold only these, while `id`, `updatedAt` and
    /// `version` always come back. `nil` answers every column.
    ///
    /// Refused with a validation error naming `columns` for more than 64 names, an empty list, an empty name or a
    /// name the table does not declare.
    public var columns: [String]?

    public init(
        limit: Int? = nil, cursor: String? = nil, filter: String? = nil, sort: TableSort? = nil,
        direction: SortDirection? = nil, columns: [String]? = nil
    ) {
        self.limit = limit
        self.cursor = cursor
        self.filter = filter
        self.sort = sort
        self.direction = direction
        self.columns = columns
    }

    var core: MarfaCore.RowsAsked {
        MarfaCore.RowsAsked(
            limit: limit.map { UInt32(clamping: $0) }, cursor: cursor, filter: filter, sort: sort?.text,
            direction: direction?.core, columns: columns)
    }
}

/// A row of an item's table.
///
/// A row is never an item: it has no tags or edges, and its `version` names the state the row is in.
public struct TableRow: Sendable, Hashable {
    public var id: String
    /// The row's values by column; a column with no value is left out.
    public var values: JSONObject
    public var updatedAt: String
    /// The server's version of the row, which a ``RowOperation/delete(id:version:)`` may name; `nil` for a row only a
    /// waiting write made.
    public var version: Int64?
    /// The columns of type `item` that name an item the key cannot read, left out of `values`.
    public var withheld: [String]

    public init(
        id: String, values: JSONObject = [:], updatedAt: String, version: Int64? = nil, withheld: [String] = []
    ) {
        self.id = id
        self.values = values
        self.updatedAt = updatedAt
        self.version = version
        self.withheld = withheld
    }
}

/// A page of a table's rows.
public struct TableRowPage: Sendable, Hashable {
    public var rows: [TableRow]
    /// Pass it as ``RowsQuery/cursor`` for the next page; `nil` when there are no more.
    public var nextCursor: String?

    public init(rows: [TableRow] = [], nextCursor: String? = nil) {
        self.rows = rows
        self.nextCursor = nextCursor
    }
}

/// The totals of a table's columns that add up, over the rows a filter selects.
public struct TableTotals: Sendable, Hashable {
    public var rowCount: Int64
    /// For each column that adds up, an object with the way it adds up (`sum`, `count`, `average`, `min` or
    /// `max`) as its one key.
    public var totals: JSONObject

    public init(rowCount: Int64 = 0, totals: JSONObject = [:]) {
        self.rowCount = rowCount
        self.totals = totals
    }
}

/// The span of dates that a grouping of a date or datetime column, or a relative date in a filter, counts as one.
public enum DateBucket: Sendable, Hashable, CaseIterable {
    case day
    /// Weeks start on Monday.
    case week
    case month
    case year

    init(_ core: MarfaCore.DateBucket) {
        switch core {
        case .day: self = .day
        case .week: self = .week
        case .month: self = .month
        case .year: self = .year
        }
    }

    var core: MarfaCore.DateBucket {
        switch self {
        case .day: .day
        case .week: .week
        case .month: .month
        case .year: .year
        }
    }
}

/// One grouping of a table's rows: by a column's value, or by the date a bucket of it starts on.
public struct RowGrouping: Sendable, Hashable {
    public var column: String
    public var bucket: DateBucket?

    public init(column: String, bucket: DateBucket? = nil) {
        self.column = column
        self.bucket = bucket
    }

    var core: MarfaCore.RowGrouping {
        MarfaCore.RowGrouping(by: "values.\(column)", bucket: bucket?.core)
    }
}

/// The rows that share one key, with the totals of their columns that add up.
public struct TableGroup: Sendable, Hashable {
    /// The shared value: a string, number or boolean, a bucket's first date as `YYYY-MM-DD`, or `null` for rows with
    /// none.
    public var key: JSONValue
    public var rowCount: Int64
    public var totals: JSONObject
    /// With two groupings, the groups of the second over this group's rows; empty otherwise.
    public var groups: [TableGroup]

    public init(key: JSONValue, rowCount: Int64, totals: JSONObject = [:], groups: [TableGroup] = []) {
        self.key = key
        self.rowCount = rowCount
        self.totals = totals
        self.groups = groups
    }
}

/// The totals of a table's columns that add up, over the rows a filter selects and over each group of them.
public struct TableGroups: Sendable, Hashable {
    public var rowCount: Int64
    public var totals: JSONObject
    /// The groups of the first grouping, ordered by key with the `null` group last.
    public var groups: [TableGroup]

    public init(rowCount: Int64 = 0, totals: JSONObject = [:], groups: [TableGroup] = []) {
        self.rowCount = rowCount
        self.totals = totals
        self.groups = groups
    }
}

/// What a read of a table answered: from the copy with `held` set where it holds the table whole, otherwise from
/// the server, which needs it to be reachable.
public struct TableAnswer<Value: Sendable & Hashable>: Sendable, Hashable {
    public var value: Value
    public var held: Bool

    public init(_ value: Value, held: Bool) {
        self.value = value
        self.held = held
    }
}

/// One change to a row of a table.
public enum RowOperation: Sendable, Hashable {
    /// Writes the whole row, replacing it where it exists. The server makes an `id` left `nil`.
    case put(id: String? = nil, values: JSONObject)
    /// Sets only the columns `values` names; `null` clears a column.
    case patch(id: String, values: JSONObject)
    /// Deletes the row. With a `version`, only while the server's row is still at it. A delete naming none takes the
    /// version the copy last had from the server for the row, and names none where the copy does not hold the table
    /// whole or the row exists only as a waiting write made it.
    ///
    /// Where the row has changed, the server refuses the whole batch with the reason `row_changed`. The write stays
    /// `refused` in the queue, and the copy shows the server's row.
    case delete(id: String, version: Int64? = nil)

    var core: MarfaCore.JsonObject {
        switch self {
        case .put(let id, let values):
            var object: JSONObject = ["op": "put"]
            if let id { object["id"] = .string(id) }
            object["values"] = .object(values)
            return object.core
        case .patch(let id, let values):
            return JSONObject([("op", "patch"), ("id", .string(id)), ("values", .object(values))]).core
        case .delete(let id, let version):
            var object: JSONObject = ["op": "delete", "id": .string(id)]
            if let version { object["version"] = .integer(version) }
            return object.core
        }
    }
}

extension TableAnswer where Value == TableRowPage {
    init(page core: MarfaCore.JsonObject) throws {
        let object = JSONObject(core)
        let held = try object.held()
        let data = try object.array("data")
        let rows = try data.map { try TableRow($0) }
        let next: String?
        switch object["next_cursor"] {
        case .string(let cursor): next = cursor
        case .null, nil: next = nil
        default: throw MarfaError.decoding(message: "a page of rows answered a next_cursor that is not text")
        }
        self.init(TableRowPage(rows: rows, nextCursor: next), held: held)
    }
}

extension TableAnswer where Value == TableRow {
    init(row core: MarfaCore.JsonObject) throws {
        let object = JSONObject(core)
        self.init(try TableRow(.object(object)), held: try object.held())
    }
}

extension TableAnswer where Value == TableTotals {
    init(totals core: MarfaCore.JsonObject) throws {
        let object = JSONObject(core)
        guard case .integer(let count) = object["row_count"] else {
            throw MarfaError.decoding(message: "a table's totals answered a row_count that is not an integer")
        }
        guard case .object(let totals) = object["totals"] else {
            throw MarfaError.decoding(message: "a table's totals answered totals that are not an object")
        }
        self.init(TableTotals(rowCount: count, totals: totals), held: try object.held())
    }
}

extension TableAnswer where Value == TableGroups {
    init(groups core: MarfaCore.JsonObject) throws {
        let object = JSONObject(core)
        let value = try TableGroups(.object(object), what: "a table's groups")
        self.init(value, held: try object.held())
    }
}

extension TableGroups {
    fileprivate init(_ value: JSONValue, what: String) throws {
        guard case .object(let object) = value, case .integer(let count) = object["row_count"],
            case .object(let totals) = object["totals"]
        else {
            throw MarfaError.decoding(message: "\(what) answered without a row_count and totals")
        }
        var groups: [TableGroup] = []
        if let named = object["groups"] {
            guard case .array(let list) = named else {
                throw MarfaError.decoding(message: "\(what) answered groups that are not a list")
            }
            groups = try list.map { try TableGroup($0) }
        }
        self.init(rowCount: count, totals: totals, groups: groups)
    }
}

extension TableGroup {
    fileprivate init(_ value: JSONValue) throws {
        guard case .object(let object) = value, let key = object["key"], case .integer(let count) = object["row_count"],
            case .object(let totals) = object["totals"]
        else {
            throw MarfaError.decoding(message: "a group of a table answered without a key, row_count and totals")
        }
        var groups: [TableGroup] = []
        if let named = object["groups"] {
            guard case .array(let list) = named else {
                throw MarfaError.decoding(message: "a group of a table answered groups that are not a list")
            }
            groups = try list.map { try TableGroup($0) }
        }
        self.init(key: key, rowCount: count, totals: totals, groups: groups)
    }
}

extension TableRow {
    fileprivate init(_ value: JSONValue) throws {
        guard case .object(let object) = value, case .string(let id) = object["id"],
            case .object(let values) = object["values"], case .string(let updatedAt) = object["updated_at"]
        else {
            throw MarfaError.decoding(message: "a row of a table answered without an id, values and updated_at")
        }
        var withheld: [String] = []
        if let named = object["withheld"] {
            guard case .array(let columns) = named, let names = columns.map(\.string) as? [String] else {
                throw MarfaError.decoding(message: "a row of a table answered withheld columns that are not text")
            }
            withheld = names
        }
        var version: Int64?
        switch object["version"] {
        case .integer(let number): version = number
        case .null, nil: version = nil
        default: throw MarfaError.decoding(message: "a row of a table answered a version that is not an integer")
        }
        self.init(id: id, values: values, updatedAt: updatedAt, version: version, withheld: withheld)
    }
}

extension JSONObject {
    fileprivate func held() throws -> Bool {
        guard case .bool(let held) = self["held"] else {
            throw MarfaError.decoding(message: "a table read answered without saying whether the copy held it")
        }
        return held
    }

    fileprivate func array(_ key: String) throws -> [JSONValue] {
        guard case .array(let values) = self[key] else {
            throw MarfaError.decoding(message: "a table read answered \(key) that is not a list")
        }
        return values
    }
}
