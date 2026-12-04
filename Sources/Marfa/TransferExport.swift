import Foundation
internal import MarfaCore

/// Which items an export writes.
public enum ItemSelection: Sendable, Hashable {
    /// The items of one type, optionally narrowed by a property filter in the server's filter grammar. The columns are
    /// the type's fields, and items of its subtypes are left out and counted.
    case type(String, filter: String? = nil)
    /// The items a property filter selects, which must all be of one type.
    case filter(String)
    /// The items a saved view lists, in its order, which must all be of one type.
    case view(String)
}

extension Server {
    /// Writes the items `selection` names to a new file at `destination`, a record at a time, and answers what it wrote.
    ///
    /// Nothing is at `destination` until the export is whole: it is written in a temporary folder on the volume of
    /// `destination` and moved into place, replacing a file there, so no other file is created beside it. A
    /// cancellation, a failed request or a refusal leaves `destination` as it was. `requestTimeout` limits each
    /// request.
    ///
    /// Throws `invalid` for a `destination` that is not a file URL, an id or type that is not a path name, a `format`
    /// no export writes, `options` the format refuses, items of more than one type with none named, and a selection
    /// that matches no item, so there is no type to take the columns from; `notFound` for a type or view the server
    /// does not have; `io` for a file that cannot be written.
    ///
    /// A `destination` that is an existing folder or package is refused with `io` and never replaced, and so is one
    /// whose folder does not exist.
    public func exportItems(
        _ selection: ItemSelection, as format: TransferFormat, to destination: URL,
        options: ExportOptions = ExportOptions(), requestTimeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ExportReport {
        let chosen: String?
        let filter: String?
        let view: String?
        switch selection {
        case .type(let type, let narrowed): (chosen, filter, view) = (type, narrowed, nil)
        case .filter(let narrowed): (chosen, filter, view) = (nil, narrowed, nil)
        case .view(let id): (chosen, filter, view) = (nil, nil, id)
        }
        if let chosen { try pathPiece(chosen, "the type") }
        if let view { try pathPiece(view, "the view id") }
        let partial = try PartialFile.beside(destination)
        do throws(MarfaError) {
            let run = ItemRun(format: format.core, options: options.core, chosen: chosen, sink: partial)
            if let chosen {
                let fields = try await typeFields(of: chosen, timeout: requestTimeout)
                try await transferCall { try run.begin(type: chosen, fields: fields) }
            }
            if let view {
                try await walk("/views/\(Server.segment(view))/items", limit: 100, timeout: requestTimeout) {
                    (items: [JSONValue]) async throws(MarfaError) in
                    try await run.take(items, from: self, timeout: requestTimeout, tagged: .bulk)
                }
            } else {
                var query: [URLQueryItem] = []
                if let chosen { query.append(URLQueryItem(name: "type", value: chosen)) }
                if let filter { query.append(URLQueryItem(name: "filter", value: filter)) }
                query += [
                    URLQueryItem(name: "state", value: "active,archived"),
                    URLQueryItem(name: "include", value: "metadata"),
                ]
                try await walk("/items", query: query, limit: 500, timeout: requestTimeout) {
                    (entries: [JSONValue]) async throws(MarfaError) in
                    try await run.take(entries, from: self, timeout: requestTimeout, tagged: .entries)
                }
            }
            let report = try await transferCall { try run.finish(viewed: view != nil) }
            try partial.publish()
            return report
        } catch {
            partial.discard()
            throw error
        }
    }

    /// Writes the rows of the table `table` of the item `item` to a new file at `destination`, a record at a time, and
    /// answers what it wrote.
    ///
    /// Nothing is at `destination` until the export is whole, as for ``exportItems(_:as:to:options:requestTimeout:)``.
    ///
    /// Throws `invalid` for a `destination` that is not a file URL, an id or table that is not a path name, a table
    /// the item does not hold, a `format` no export writes and `options` the format refuses; `notFound` for an item the
    /// server does not have; `io` for a file that cannot be written. A `destination` that is an existing folder or
    /// package, or whose folder does not exist, is refused with `io` and never replaced.
    public func exportRows(
        of item: String, in table: String, as format: TransferFormat, to destination: URL,
        options: ExportOptions = ExportOptions(), requestTimeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ExportReport {
        try pathPiece(item, "the item id")
        try pathPiece(table, "the table name")
        let partial = try PartialFile.beside(destination)
        do throws(MarfaError) {
            let columns = try await tableColumns(of: item, in: table, timeout: requestTimeout)
            let run = try await transferCall { [core = format.core, written = options.core] in
                try RowRun(format: core, options: written, columns: columns, sink: partial)
            }
            try await walk(
                "/items/\(Server.segment(item))/tables/\(Server.segment(table))/rows", limit: 1000,
                timeout: requestTimeout
            ) { (rows: [JSONValue]) async throws(MarfaError) in
                try await transferCall { try run.take(rows) }
            }
            let report = try await transferCall { try run.finish() }
            try partial.publish()
            return report
        } catch {
            partial.discard()
            throw error
        }
    }

    // Each page is read whole, so a cursor the server names twice stops the export instead of going round again.
    private func walk(
        _ path: String, query: [URLQueryItem] = [], limit: Int, timeout: Duration,
        each: ([JSONValue]) async throws(MarfaError) -> Void
    ) async throws(MarfaError) {
        var cursor: String?
        var seen: Set<String> = []
        while true {
            if Task.isCancelled { throw .canceled(message: "the export was canceled, and wrote nothing") }
            var asked = query + [URLQueryItem(name: "limit", value: String(limit))]
            if let cursor { asked.append(URLQueryItem(name: "cursor", value: cursor)) }
            let page = try await transferJSON(send("GET", path, query: asked, timeout: timeout), from: origin)
            guard let data = page.object?["data"]?.array else {
                throw .decoding(
                    message: "\(origin) did not answer a page of data, so the export stopped and wrote nothing")
            }
            try await each(data)
            guard let next = page.object?["next_cursor"]?.string else { return }
            guard seen.insert(next).inserted else {
                throw .decoding(
                    message:
                        "\(origin) named a cursor it had named before, so the export stopped and wrote nothing rather than go round again"
                )
            }
            cursor = next
        }
    }
}

private final class RowRun: @unchecked Sendable {
    let exporter: TransferExporter
    let sink: PartialFile
    let columns: Set<String>
    var withheld = 0
    var undeclaredRows = 0
    var undeclared: Set<String> = []

    init(
        format: MarfaCore.TransferFormat, options: MarfaCore.ExportOptions, columns: JSONObject, sink: PartialFile
    ) throws {
        exporter = try TransferExporter.forRows(format: format, columns: columns.core, options: options)
        self.sink = sink
        self.columns = Set(columns.keys)
        try sink.write(exporter.start())
    }

    func take(_ rows: [JSONValue]) throws {
        for row in rows {
            guard let id = row.object?["id"]?.string else {
                throw MarfaError.decoding(message: "a row came with no id, so the export stopped and wrote nothing")
            }
            let values = row.object?["values"]?.object ?? JSONObject()
            if row.object?["withheld"]?.array?.isEmpty == false { withheld += 1 }
            let stray = values.keys.filter { !columns.contains($0) }
            if !stray.isEmpty {
                undeclaredRows += 1
                undeclared.formUnion(stray)
            }
            try sink.write(exporter.row(id: id, values: values.core))
        }
    }

    func finish() throws -> ExportReport {
        try sink.write(exporter.finish())
        let counts = try exporter.counts()
        return ExportReport(
            records: counts.records, formulaCells: counts.formulaCells, guardedCells: counts.guarded, type: nil,
            leftOut: [:], undeclaredRecords: undeclaredRows, undeclaredNames: undeclared.sorted(),
            rowsWithWithheldItems: withheld)
    }
}

private enum Tagging {
    case entries
    case bulk
}

private final class ItemRun: @unchecked Sendable {
    let format: MarfaCore.TransferFormat
    let options: MarfaCore.ExportOptions
    let chosen: String?
    let sink: PartialFile
    var typeID: String?
    var fields: Set<String> = []
    var exporter: TransferExporter?
    var leftOut: [String: Int] = [:]
    var undeclaredItems = 0
    var undeclared: Set<String> = []

    init(format: MarfaCore.TransferFormat, options: MarfaCore.ExportOptions, chosen: String?, sink: PartialFile) {
        self.format = format
        self.options = options
        self.chosen = chosen
        self.sink = sink
    }

    func begin(type: String, fields: JSONObject) throws {
        let made = try TransferExporter.forItems(format: format, fields: fields.core, options: options)
        try sink.write(made.start())
        self.fields = Set(fields.keys)
        typeID = type
        exporter = made
    }

    func take(_ entries: [JSONValue], from server: Server, timeout: Duration, tagged: Tagging) async throws(MarfaError)
    {
        if exporter == nil, let first = entries.first {
            let type = Self.item(of: first)?["type"]?.string ?? ""
            let fields = try await server.typeFields(of: type, timeout: timeout)
            try await transferCall { try self.begin(type: type, fields: fields) }
        }
        var tags: [String: [String]] = [:]
        if case .bulk = tagged, !entries.isEmpty {
            let ids = entries.compactMap { Self.item(of: $0)?["id"]?.string }
            let asked: JSONValue = .object([
                "ids": .array(ids.map { .string($0) }), "include": .array([.string("metadata")]),
            ])
            let held = try await transferJSON(
                server.send(
                    "POST", "/items/bulk-get", body: Data(try Self.text(asked).utf8), timeout: timeout),
                from: server.origin)
            for entry in held.object?["metadata"]?.array ?? [] {
                if let id = entry.object?["item_id"]?.string {
                    tags[id] = (entry.object?["tags"]?.array ?? []).compactMap(\.string)
                }
            }
        }
        try await transferCall { [tags] in
            for entry in entries {
                let item = Self.item(of: entry)
                try self.write(entry, tags: tags[item?["id"]?.string ?? ""] ?? Self.tags(in: entry))
            }
        }
    }

    private func write(_ entry: JSONValue, tags: [String]) throws {
        let item = Self.item(of: entry)
        guard let id = item?["id"]?.string else {
            throw MarfaError.decoding(message: "an item came with no id, so the export stopped and wrote nothing")
        }
        guard let occurredAt = item?["occurred_at"]?.string else {
            throw MarfaError.decoding(
                message: "an item came with no occurred_at, so the export stopped and wrote nothing")
        }
        let held = item?["type"]?.string ?? ""
        guard held == typeID, let exporter else {
            leftOut[held, default: 0] += 1
            return
        }
        let properties = item?["properties"]?.object ?? JSONObject()
        let stray = properties.keys.filter { !fields.contains($0) }
        if !stray.isEmpty {
            undeclaredItems += 1
            undeclared.formUnion(stray)
        }
        try sink.write(exporter.item(id: id, properties: properties.core, tags: tags, occurredAt: occurredAt))
    }

    func finish(viewed: Bool) throws -> ExportReport {
        guard let exporter, let typeID else {
            throw MarfaError.invalid(
                message: viewed
                    ? "the view lists no item, so there is no type to take the columns from"
                    : "no item matched, so there is no type to take the columns from; name the type")
        }
        if chosen == nil, !leftOut.isEmpty {
            let own = "\(typeID) (\(try exporter.counts().records))"
            let others = leftOut.sorted { $0.key < $1.key }.map { "\($0.key) (\($0.value))" }
            let seen = ([own] + others).joined(separator: ", ")
            throw MarfaError.invalid(
                message: "the items are of more than one type: \(seen); name the one to export, "
                    + "and nothing was written")
        }
        try sink.write(exporter.finish())
        let counts = try exporter.counts()
        return ExportReport(
            records: counts.records, formulaCells: counts.formulaCells, guardedCells: counts.guarded, type: typeID,
            leftOut: leftOut, undeclaredRecords: undeclaredItems, undeclaredNames: undeclared.sorted(),
            rowsWithWithheldItems: 0)
    }

    private static func item(of entry: JSONValue) -> JSONObject? {
        entry.object?["item"]?.object ?? entry.object
    }

    private static func tags(in entry: JSONValue) -> [String] {
        let metadata = entry.object?["metadata"]?.object ?? item(of: entry)?["metadata"]?.object
        return (metadata?["tags"]?.array ?? []).compactMap(\.string)
    }

    private static func text(_ value: JSONValue) throws(MarfaError) -> String {
        do {
            return try value.json()
        } catch {
            throw .invalid(message: "a request body could not be written")
        }
    }
}

final class PartialFile: @unchecked Sendable {
    private let handle: FileHandle
    private let folder: URL
    private let path: URL
    private let destination: URL

    private init(handle: FileHandle, folder: URL, path: URL, destination: URL) {
        self.handle = handle
        self.folder = folder
        self.path = path
        self.destination = destination
    }

    // The file is written in a temporary folder on the destination's volume, so nothing else is created beside the
    // destination, which a sandboxed app granted that one file could not do.
    static func beside(_ destination: URL) throws(MarfaError) -> PartialFile {
        guard destination.isFileURL, !destination.lastPathComponent.isEmpty else {
            throw .invalid(message: "the destination of an export is a file URL")
        }
        let target = destination.standardizedFileURL
        let name = target.lastPathComponent
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: target.path, isDirectory: &isFolder), isFolder.boolValue {
            throw .io(message: "\(name) is a folder, so the export was not written. Choose a file name.")
        }
        var holdsFolder: ObjCBool = false
        let parent = target.deletingLastPathComponent().path
        guard FileManager.default.fileExists(atPath: parent, isDirectory: &holdsFolder), holdsFolder.boolValue else {
            throw .io(message: "the folder for \(name) does not exist, so the export was not written")
        }
        let folder: URL
        do {
            folder = try FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        } catch {
            throw .io(message: "\(name) could not be written: \(error.localizedDescription)")
        }
        let path = folder.appendingPathComponent(UUID().uuidString)
        let descriptor = open(path.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: folder)
            throw .io(message: "\(name) could not be written: \(reason)")
        }
        return PartialFile(
            handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), folder: folder, path: path,
            destination: target)
    }

    func write(_ data: Data) throws {
        do {
            try handle.write(contentsOf: data)
        } catch {
            throw MarfaError.io(message: "the export could not be written: \(error.localizedDescription)")
        }
    }

    func publish() throws(MarfaError) {
        do {
            try handle.synchronize()
            try handle.close()
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: path)
        } catch {
            throw .io(message: "the export could not be moved into place: \(error.localizedDescription)")
        }
        try? FileManager.default.removeItem(at: folder)
    }

    func discard() {
        try? handle.close()
        try? FileManager.default.removeItem(at: folder)
    }
}
