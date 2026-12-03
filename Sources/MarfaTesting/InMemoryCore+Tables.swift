#if DEBUG
import MarfaCore

extension InMemoryCore {
    private func unsupported<T>(_ call: String) throws -> T {
        throw FakeCopyError.unsupported(call: call)
    }

    func holdTable(typeId: String, table: String, stop: Stop?) throws -> TableHold {
        try unsupported("tables.hold")
    }

    func letGoTable(typeId: String, table: String) throws -> Bool {
        false
    }

    func heldTables() throws -> HeldTables {
        HeldTables(choices: [], tables: [])
    }

    func fillTables(stop: Stop?) throws -> TableFill? {
        try unsupported("tables.fill")
    }

    func tableRows(itemId: String, table: String, asked: RowsAsked?) throws -> JsonObject {
        try unsupported("tables.rows")
    }

    func tableRow(itemId: String, table: String, row: String, columns: [String]?) throws -> JsonObject {
        try unsupported("tables.row")
    }

    func tableGroups(itemId: String, table: String, asked: GroupsAsked) throws -> JsonObject {
        try unsupported("tables.groups")
    }

    func counts(ids: [String], counted: Counted) throws -> [ItemCount] {
        try unsupported("counts")
    }

    func servedCounts(ids: [String], counted: Counted) throws -> [ItemCount] {
        try unsupported("servedCounts")
    }

    func tableTotals(itemId: String, table: String, filter: String?) throws -> JsonObject {
        try unsupported("tables.totals")
    }

    func writeRows(itemId: String, table: String, operations: [JsonObject]) throws -> QueuedWrite {
        try requireItem(itemId)
        return try unsupported("tables.write")
    }

    func undoRows(itemId: String, table: String, batch: String) throws -> QueuedWrite {
        try requireItem(itemId)
        return try unsupported("tables.undo")
    }

    private func requireItem(_ id: String) throws {
        guard state.withLock({ $0.items[id] != nil }) else { throw Refuse.item(id) }
    }
}
#endif
