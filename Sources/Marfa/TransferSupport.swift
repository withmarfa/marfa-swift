import Foundation
internal import MarfaCore

// The transfer objects are pure and bound to no store, so no `CoreHolder` lease is taken. Each call still runs on the
// core queue and past a cancellation, so an answer already received is never lost before the machine has it.
func transferCall<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws(MarfaError) -> T {
    do {
        return try await background(work)
    } catch let error as MarfaCore.MarfaError {
        throw MarfaError(error)
    } catch let error as MarfaError {
        throw error
    } catch is CancellationError {
        throw .canceled(message: "the call was canceled")
    } catch {
        throw .fault(message: "a transfer call ended with an error the package does not know: \(error)")
    }
}

// A name is one segment of a path, so one that holds a separator, a dot segment or anything outside this set could
// reach another route.
func pathPiece(_ name: String, _ what: String) throws(MarfaError) {
    let fits =
        !name.isEmpty && name != "." && name != ".."
        && name.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x5F || byte == 0x2E || byte == 0x2D
        }
    guard fits else {
        throw .invalid(
            message:
                "\(what) \"\(name)\" is not one: it holds letters, digits, hyphens, underscores and points only")
    }
}

func transferJSON(_ data: Data, from origin: String) throws(MarfaError) -> JSONValue {
    do {
        return try JSONValue(json: String(decoding: data, as: UTF8.self))
    } catch {
        throw .decoding(message: "\(origin) answered in a form this build cannot read")
    }
}

extension Server {
    // A `core.table` item holds its one table in its own properties, which its type does not declare.
    func tableColumns(of item: String, in table: String, timeout: Duration) async throws(MarfaError) -> JSONObject {
        let held = try await transferJSON(
            send("GET", "/items/\(Server.segment(item))", timeout: timeout), from: origin)
        let body = held.object?["item"]?.object ?? held.object
        guard let typeID = body?["type"]?.string else {
            throw .decoding(message: "\(origin) answered an item that names no type")
        }
        let definition = try await typeDefinition(typeID, timeout: timeout)
        if let columns = definition["tables"]?.object?[table]?.object?["columns"]?.object { return columns }
        if typeID == Self.ownTableType, table == Self.ownTable,
            let columns = body?["properties"]?.object?[Self.ownColumns]?.object
        {
            return columns
        }
        var declared = definition["tables"]?.object?.keys ?? []
        if typeID == Self.ownTableType { declared.append(Self.ownTable) }
        let tables =
            declared.isEmpty
            ? "the item is of type \(typeID), which declares no table, so it holds no table named \"\(table)\""
            : "the item, of type \(typeID), holds no table named \"\(table)\"; its tables are: "
                + declared.joined(separator: ", ")
        throw .invalid(message: tables)
    }

    func typeFields(of type: String, timeout: Duration) async throws(MarfaError) -> JSONObject {
        try await typeDefinition(type, timeout: timeout)["fields"]?.object ?? JSONObject()
    }

    private func typeDefinition(_ type: String, timeout: Duration) async throws(MarfaError) -> JSONObject {
        let answer = try await transferJSON(
            send("GET", "/types/\(Server.segment(type))", timeout: timeout), from: origin)
        guard let definition = answer.object else {
            throw .decoding(message: "\(origin) answered a type in a form this build cannot read")
        }
        return definition
    }

    private static let ownTableType = "core.table"
    private static let ownTable = "table"
    private static let ownColumns = "columns"
}
