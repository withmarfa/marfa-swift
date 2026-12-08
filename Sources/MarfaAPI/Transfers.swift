import Foundation
public import Marfa
public import MarfaTypes

/// An import the server has read and previewed, and written nothing for.
public struct PreparedImport: Sendable {
    public let id: String
    public let preview: Components.Schemas.TransferPreview
    /// The reading of the transfer that carried the preview.
    public let transfer: Components.Schemas.Transfer

    let server: Server
    let requestTimeout: Duration
    let sleep: @Sendable (Duration) async throws -> Void

    /// Writes what the preview showed, waits for the transfer to end and returns its report.
    ///
    /// A canceled task cancels the transfer and throws `CancellationError`. Throws ``TransferFailure`` when the
    /// transfer ends in any phase but `completed`; a record the server refused is in the report of a completed one.
    public func confirm(onUpdate: TransferUpdate? = nil) async throws -> Components.Schemas.TransferReport {
        let run = TransferRun(
            client: Client(server, timeout: requestTimeout), sleep: sleep, onUpdate: onUpdate)
        do {
            try await run.confirm(id)
        } catch let error as MarfaError {
            throw Task.isCancelled ? CancellationError() : TransferFailure(request: error, id: id)
        }
        let ended = try await run.finish(id)
        guard let report = ended.report?.value1 else {
            throw TransferFailure(unreadable: ended)
        }
        return report
    }

    /// Cancels the transfer, so the preview is dropped and nothing is saved.
    public func cancel() async throws {
        _ = try await server.cancelTransfer(id, requestTimeout: requestTimeout)
    }
}

extension Server {
    /// Uploads `file`, has the server read it and returns the preview of what it would write.
    ///
    /// `format` comes from the file's extension where `nil`. Nothing is saved until
    /// ``PreparedImport/confirm(onUpdate:)``. A canceled task cancels the transfer and throws `CancellationError`.
    /// Throws ``TransferFailure`` once the transfer exists, and `requestTimeout` limits each request.
    public func prepareImport(
        file: URL, to target: ImportTarget, format: TransferFormat? = nil, options: ImportOptions = .init(),
        requestTimeout: Duration = .seconds(30), onUpdate: TransferUpdate? = nil
    ) async throws -> PreparedImport {
        try await prepareImport(
            file: file, to: target, format: format, options: options, requestTimeout: requestTimeout,
            sleep: { try await Task.sleep(for: $0) }, onUpdate: onUpdate)
    }

    /// Writes the items `selection` names to `destination` and returns the report.
    ///
    /// The file is written beside `destination` and moved over it only once it has arrived whole, so a failure
    /// leaves `destination` as it was.
    @discardableResult
    public func exportItems(
        _ selection: ItemSelection, to destination: URL, format: TransferFormat? = nil,
        options: ExportOptions = .init(), requestTimeout: Duration = .seconds(30),
        onUpdate: TransferUpdate? = nil
    ) async throws -> Components.Schemas.TransferExportReport {
        let wire = try exportRequest(
            format: format, destination: destination, options: options
        ) { format in
            switch selection {
            case .type(let type, let filter): .init(format: format, _type: type, filter: filter)
            case .view(let view, let type): .init(format: format, _type: type, view: view)
            }
        }
        return try await export(
            wire, to: destination, requestTimeout: requestTimeout, sleep: { try await Task.sleep(for: $0) },
            onUpdate: onUpdate)
    }

    /// Writes the rows of the table `table` of the item `item` to `destination` and returns the report.
    @discardableResult
    public func exportRows(
        item: String, table: String, to destination: URL, format: TransferFormat? = nil,
        options: ExportOptions = .init(), requestTimeout: Duration = .seconds(30),
        onUpdate: TransferUpdate? = nil
    ) async throws -> Components.Schemas.TransferExportReport {
        let wire = try exportRequest(
            format: format, destination: destination, options: options
        ) { format in .init(format: format, item: item, table: table) }
        return try await export(
            wire, to: destination, requestTimeout: requestTimeout, sleep: { try await Task.sleep(for: $0) },
            onUpdate: onUpdate)
    }

    /// Reads a transfer, such as one a failure's ``TransferFailure/id`` names.
    public func transfer(_ id: String, requestTimeout: Duration = .seconds(30)) async throws
        -> Components.Schemas.Transfer
    {
        try await TransferRun(client: Client(self, timeout: requestTimeout), sleep: { _ in }, onUpdate: nil)
            .read(id)
    }

    /// Cancels a transfer that has not ended and returns its reading; one that has ended is returned as it is.
    @discardableResult
    public func cancelTransfer(_ id: String, requestTimeout: Duration = .seconds(30)) async throws
        -> Components.Schemas.Transfer
    {
        try await TransferRun(client: Client(self, timeout: requestTimeout), sleep: { _ in }, onUpdate: nil)
            .cancel(id)
    }

    func prepareImport(
        file: URL, to target: ImportTarget, format: TransferFormat?, options: ImportOptions,
        requestTimeout: Duration, sleep: @escaping @Sendable (Duration) async throws -> Void,
        onUpdate: TransferUpdate?
    ) async throws -> PreparedImport {
        let format = try Self.format(of: file, given: format)
        let hash = try await uploadForTransfer(file, as: format, timeout: requestTimeout)
        let run = TransferRun(client: Client(self, timeout: requestTimeout), sleep: sleep, onUpdate: onUpdate)
        let started = try await run.start(
            .case1(.init(_import: Self.importRequest(blob: hash, format: format, target: target, options: options))))
        let previewed = try await run.follow(started.id) { $0.phase == .previewed }
        guard previewed.phase == .previewed, let preview = previewed.preview else {
            throw previewed.phase == .previewed
                ? TransferFailure(unreadable: previewed) : TransferFailure(ending: previewed)
        }
        return PreparedImport(
            id: previewed.id, preview: preview, transfer: previewed, server: self, requestTimeout: requestTimeout,
            sleep: sleep)
    }

    func export(
        _ request: Components.Schemas.TransferExport, to destination: URL, requestTimeout: Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void, onUpdate: TransferUpdate?
    ) async throws -> Components.Schemas.TransferExportReport {
        let run = TransferRun(client: Client(self, timeout: requestTimeout), sleep: sleep, onUpdate: onUpdate)
        let started = try await run.start(.case2(.init(export: request)))
        let ended = try await run.finish(started.id)
        guard let report = ended.report?.value2 else { throw TransferFailure(unreadable: ended) }
        do {
            _ = try await download(
                "/transfers/\(started.id)/file", query: [], accepting: "*/*", to: destination, timeout: requestTimeout,
                size: report.sizeBytes.map(Int64.init), intact: { _ in true })
        } catch {
            throw Task.isCancelled ? CancellationError() : TransferFailure(request: error, id: started.id)
        }
        return report
    }

    private func exportRequest(
        format: TransferFormat?, destination: URL, options: ExportOptions,
        _ make: (Components.Schemas.TransferExport.FormatPayload) -> Components.Schemas.TransferExport
    ) throws(MarfaError) -> Components.Schemas.TransferExport {
        _ = try checkedDestination(destination)
        let chosen = try Self.format(of: destination, given: format)
        var request = make(try chosen.exportWire())
        request.guardFormulas = options.guardFormulas ? true : nil
        return request
    }

    private static func format(of file: URL, given: TransferFormat?) throws(MarfaError) -> TransferFormat {
        if let given { return given }
        guard let format = TransferFormat(fileExtension: file.pathExtension) else {
            let name = file.pathExtension.isEmpty ? "no extension" : "the extension \"\(file.pathExtension)\""
            throw .invalid(
                message:
                    "\(file.lastPathComponent) has \(name), which names no format: use csv, tsv, json, jsonl or xlsx")
        }
        return format
    }

    private func uploadForTransfer(_ file: URL, as format: TransferFormat, timeout: Duration) async throws -> String {
        do {
            let data = try await upload("POST", "/blobs", mediaType: format.mediaType, from: file, timeout: timeout)
            return try JSONDecoder().decode(UploadedBlob.self, from: data).hash
        } catch let error as MarfaError {
            throw Task.isCancelled ? CancellationError() : error
        } catch {
            throw Task.isCancelled
                ? CancellationError()
                : MarfaError.decoding(message: "the server answered the upload without a blob hash")
        }
    }

    private static func importRequest(
        blob: String, format: TransferFormat, target: ImportTarget, options: ImportOptions
    ) -> Components.Schemas.TransferImport {
        var request = Components.Schemas.TransferImport(blob: blob, format: format.importWire)
        switch target {
        case .items(let type, let name):
            request._type = type
            request.name = name
        case .rows(let item, let table):
            request.item = item
            request.table = table
        case .newTable(let title):
            request.newTable = title
        }
        request.sheet = options.sheet
        request.encoding = options.encoding
        request.map = options.map.isEmpty ? nil : .init(additionalProperties: options.map)
        request.skip = options.skip.isEmpty ? nil : options.skip
        request.matchKey = options.matchKey
        request.matchId = options.matchID
        request.kinds = options.kinds.isEmpty ? nil : .init(additionalProperties: options.kinds)
        request.blanks = options.clearBlanks ? .clear : nil
        request.dateFormats = options.dateFormats.isEmpty ? nil : .init(additionalProperties: options.dateFormats)
        request.timeZone = options.timeZone
        request.links = options.links.isEmpty ? nil : options.links
        return request
    }
}

private struct UploadedBlob: Decodable {
    let hash: String
}
