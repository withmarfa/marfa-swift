import Foundation
public import Marfa
public import MarfaTypes

/// An import the server has read and previewed, and written nothing for.
///
/// A preview not confirmed holds one of the server's open transfers, of which it allows four, until it expires after
/// 30 minutes, so call ``cancel()`` when not confirming.
public struct PreparedImport: Sendable {
    public let id: String
    public let preview: Components.Schemas.TransferPreview
    /// The reading of the transfer that carried the preview.
    public let transfer: Components.Schemas.Transfer

    let session: TransferSession

    /// Writes what the preview showed, waits for the transfer to end and returns its report.
    ///
    /// A canceled task cancels the transfer and waits for it to end. The call then throws `CancellationError` if the
    /// confirm was never sent, and ``TransferFailure`` of kind ``TransferFailure/Kind/canceled`` once it may have
    /// been, whose ``TransferFailure/transfer`` holds what was written and the ids that undo it. A transfer that
    /// completed first returns its report.
    ///
    /// Throws ``TransferFailure`` when the transfer ends in any phase but `completed`; a record the server refused is
    /// in the report of a completed one. A confirm that never got an answer within two minutes cannot be told from one
    /// the server did not receive.
    public func confirm(onUpdate: TransferUpdate? = nil) async throws -> Components.Schemas.TransferReport {
        let session = session.with(onUpdate: onUpdate)
        let progress = TransferProgress(id: id)
        let ended = try await session.guarded(
            progress, completed: { $0 }, body: { try await session.confirmed(id, progress) })
        guard let report = ended.report?.value1 else {
            throw TransferFailure(unreadable: ended)
        }
        return report
    }

    /// Cancels the transfer and returns its ended reading: before ``confirm(onUpdate:)`` nothing is saved, and during
    /// it what was written stays.
    ///
    /// Throws ``TransferFailure`` with the code `cancel_failed` when the cancel was refused or got no answer, and
    /// `cancel_unfinished` when the transfer had not ended two minutes after it.
    ///
    /// A canceled task does not stop the cancel: the call still waits for the transfer to end and returns its reading.
    @discardableResult
    public func cancel() async throws -> Components.Schemas.Transfer {
        try await session.cancelAndEnd(id)
    }
}

extension Server {
    /// Uploads `file`, has the server read it and returns the preview of what it would write.
    ///
    /// `format` comes from the file's extension where `nil`. Nothing is saved until
    /// ``PreparedImport/confirm(onUpdate:)``, and `requestTimeout` limits each request. Each request is sent again for
    /// up to two minutes while the server is unreachable or busy, a start under one key. A start that ran out of
    /// retries throws the `MarfaError` without a transfer id.
    ///
    /// A file over 64 MiB throws `MarfaError.invalid` before anything is sent.
    ///
    /// A canceled task cancels the transfer and throws `CancellationError`. A start that never got an answer within
    /// the two minutes cannot be named or canceled, and the server expires its transfer after 30 minutes unconfirmed.
    /// Throws ``TransferFailure`` once the transfer exists.
    public func prepareImport(
        file: URL, to target: ImportTarget, format: TransferFormat? = nil, options: ImportOptions = .init(),
        requestTimeout: Duration = .seconds(30), onUpdate: TransferUpdate? = nil
    ) async throws -> PreparedImport {
        try await prepareImport(
            file: file, to: target, format: format, options: options, requestTimeout: requestTimeout,
            clock: .continuous, onUpdate: onUpdate)
    }

    /// Writes the items `selection` names to `destination` and returns the report.
    ///
    /// The file is written to a temporary folder on the destination's volume and moved over `destination` only once
    /// it has arrived whole, so a failure leaves `destination` as it was.
    ///
    /// A canceled task cancels the transfer and throws `CancellationError`. An export that completed first throws
    /// ``TransferFailure`` with the code
    /// `download_canceled` and its id, which ``downloadExport(_:to:requestTimeout:)`` takes. A start that never got an
    /// answer within two minutes cannot be named or canceled.
    @discardableResult
    public func exportItems(
        _ selection: ItemSelection, to destination: URL, format: TransferFormat? = nil,
        options: ExportOptions = .init(), requestTimeout: Duration = .seconds(30),
        onUpdate: TransferUpdate? = nil
    ) async throws -> Components.Schemas.TransferExportReport {
        var wire = try exportRequest(
            format: format, destination: destination, options: options
        ) { format in
            switch selection {
            case .filter(let filter): .init(format: format, filter: filter)
            case .type(let type, let filter): .init(format: format, _type: type, filter: filter)
            case .view(let view, let type): .init(format: format, _type: type, view: view)
            }
        }
        if options.timeZone == nil {
            let filter = try await filter(of: selection, requestTimeout: requestTimeout)
            wire.timeZone = try Self.timeZone(nil, for: filter)
        }
        return try await export(
            wire, to: destination, requestTimeout: requestTimeout, clock: .continuous, onUpdate: onUpdate)
    }

    /// Writes the rows of the table `table` of the item `item` to `destination` and returns the report.
    ///
    /// The file reaches `destination` as ``exportItems(_:to:format:options:requestTimeout:onUpdate:)`` says.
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
            wire, to: destination, requestTimeout: requestTimeout, clock: .continuous, onUpdate: onUpdate)
    }

    /// Writes the file of the completed export `id` to `destination` and returns its report.
    ///
    /// For an export whose file did not arrive, such as one a ``TransferFailure`` names. The file reaches
    /// `destination` as ``exportItems(_:to:format:options:requestTimeout:onUpdate:)`` says, and a transfer that is
    /// not a completed export throws ``TransferFailure``. A canceled task throws `CancellationError`.
    @discardableResult
    public func downloadExport(
        _ id: String, to destination: URL, requestTimeout: Duration = .seconds(30)
    ) async throws -> Components.Schemas.TransferExportReport {
        try await downloadExport(id, to: destination, requestTimeout: requestTimeout, clock: .continuous)
    }

    /// Reads a transfer, such as one a failure's ``TransferFailure/id`` names.
    ///
    /// The read is sent again for up to two minutes while the server is unreachable or busy.
    public func transfer(_ id: String, requestTimeout: Duration = .seconds(30)) async throws
        -> Components.Schemas.Transfer
    {
        try await transfer(id, requestTimeout: requestTimeout, clock: .continuous)
    }

    /// Cancels a transfer and returns its ended reading, or the status of another credential's transfer.
    ///
    /// A transfer this credential started is read for up to two minutes until it ends, and one that had ended is
    /// returned as it is. Only a credential with `instance.maintain` may cancel another credential's transfer, and
    /// the call returns the status the server answered with and does not follow it further.
    ///
    /// The cancel is sent again for up to two minutes while the server is unreachable or busy. Throws
    /// ``TransferFailure`` with the code `cancel_failed` when the cancel was refused or got no answer, and
    /// `cancel_unfinished` when a transfer this credential started had not ended.
    ///
    /// A canceled task does not stop the cancel: the call still returns what it would have.
    @discardableResult
    public func cancelTransfer(_ id: String, requestTimeout: Duration = .seconds(30)) async throws
        -> TransferCancellation
    {
        try await cancelTransfer(id, requestTimeout: requestTimeout, clock: .continuous)
    }

    func transfer(_ id: String, requestTimeout: Duration, clock: any TransferClock) async throws
        -> Components.Schemas.Transfer
    {
        try await TransferSession(self, timeout: requestTimeout, clock: clock).read(id)
    }

    func cancelTransfer(_ id: String, requestTimeout: Duration, clock: any TransferClock) async throws
        -> TransferCancellation
    {
        try await TransferSession(self, timeout: requestTimeout, clock: clock).cancelAnyTransfer(id)
    }

    func prepareImport(
        file: URL, to target: ImportTarget, format: TransferFormat?, options: ImportOptions,
        requestTimeout: Duration, clock: any TransferClock, onUpdate: TransferUpdate?
    ) async throws -> PreparedImport {
        let format = try Self.format(of: file, given: format)
        try Self.checkSize(of: file)
        let session = TransferSession(self, timeout: requestTimeout, clock: clock, onUpdate: onUpdate)
        let progress = TransferProgress()
        return try await session.guarded(
            progress, completed: { throw TransferFailure(ending: $0) },
            body: {
                let hash = try await uploadForTransfer(file, as: format, timeout: requestTimeout)
                let started = try await session.startNew(
                    .case1(
                        .init(_import: Self.importRequest(blob: hash, format: format, target: target, options: options))
                    ),
                    progress)
                let previewed = try await session.follow(started.id, progress) { $0.phase == .previewed }
                guard previewed.phase == .previewed, let preview = previewed.preview else {
                    throw previewed.phase == .previewed
                        ? TransferFailure(unreadable: previewed) : TransferFailure(ending: previewed)
                }
                return PreparedImport(
                    id: previewed.id, preview: preview, transfer: previewed, session: session.with(onUpdate: nil))
            })
    }

    func export(
        _ request: Components.Schemas.TransferExport, to destination: URL, requestTimeout: Duration,
        clock: any TransferClock, onUpdate: TransferUpdate?
    ) async throws -> Components.Schemas.TransferExportReport {
        let session = TransferSession(self, timeout: requestTimeout, clock: clock, onUpdate: onUpdate)
        let progress = TransferProgress()
        return try await session.guarded(
            progress, completed: { throw TransferFailure(downloadCanceled: $0) },
            body: {
                let started = try await session.startNew(.case2(.init(export: request)), progress)
                let ended = try await session.finish(started.id, progress)
                return try await save(ended, to: destination, session: session, requestTimeout: requestTimeout)
            })
    }

    func downloadExport(
        _ id: String, to destination: URL, requestTimeout: Duration, clock: any TransferClock
    ) async throws -> Components.Schemas.TransferExportReport {
        _ = try checkedDestination(destination)
        let session = TransferSession(self, timeout: requestTimeout, clock: clock)
        let reading: Components.Schemas.Transfer
        do {
            reading = try await session.read(id)
        } catch {
            throw Task.isCancelled ? CancellationError() : TransferFailure(request: error, id: id)
        }
        guard reading.phase == .completed else { throw TransferFailure(ending: reading) }
        return try await save(reading, to: destination, session: session, requestTimeout: requestTimeout)
    }

    // A dropped or cut-short download is fetched again within the budget a poll has, and every failure keeps the id
    // and the report, since the export itself has completed and its file can still be fetched by id.
    private func save(
        _ ended: Components.Schemas.Transfer, to destination: URL, session: TransferSession,
        requestTimeout: Duration
    ) async throws -> Components.Schemas.TransferExportReport {
        guard let report = ended.report?.value2 else { throw TransferFailure(unreadable: ended) }
        var patience = Patience(clock: session.clock)
        while true {
            do throws(MarfaError) {
                _ = try await download(
                    "/transfers/\(Self.segment(ended.id))/file", query: [], accepting: "*/*", to: destination,
                    timeout: requestTimeout, size: report.sizeBytes.map(Int64.init), intact: { _ in true })
                return report
            } catch {
                if Task.isCancelled { throw CancellationError() }
                guard let wait = patience.wait(after: error) else {
                    throw TransferFailure(request: error, id: ended.id, transfer: ended)
                }
                try await session.clock.sleep(for: wait)
            }
        }
    }

    private func exportRequest(
        format: TransferFormat?, destination: URL, options: ExportOptions,
        _ make: (Components.Schemas.TransferExport.FormatPayload) -> Components.Schemas.TransferExport
    ) throws(MarfaError) -> Components.Schemas.TransferExport {
        _ = try checkedDestination(destination)
        let chosen = try Self.format(of: destination, given: format)
        var request = make(try chosen.exportWire())
        request.guardFormulas = options.guardFormulas ? true : nil
        request.timeZone = options.timeZone?.identifier
        return request
    }

    private func filter(of selection: ItemSelection, requestTimeout: Duration) async throws -> String? {
        switch selection {
        case .filter(let filter): return filter
        case .type(_, let filter): return filter
        case .view(let id, _):
            let session = TransferSession(self, timeout: requestTimeout, clock: .continuous)
            do {
                let data = try await session.patiently { () async throws(MarfaError) -> Data in
                    try await send("GET", "/items/\(Self.segment(id))", timeout: requestTimeout)
                }
                let view = try JSONDecoder().decode(JSONObject.self, from: data)
                return view["item"]?.object?["properties"]?.object?["query"]?.object?["filter"]?.string
            } catch {
                throw Task.isCancelled ? CancellationError() : error
            }
        }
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

    private static let fileMost: UInt64 = 64 * 1024 * 1024

    private static func checkSize(of file: URL) throws(MarfaError) {
        // attributesOfItem describes a link itself, while the upload sends the file it names.
        let path = file.resolvingSymlinksInPath().path
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? UInt64) ?? 0
        if size > fileMost {
            throw .invalid(
                message:
                    "\(file.lastPathComponent) is \(size) bytes, more than the \(fileMost) bytes (64 MiB) a transfer reads; nothing was sent or saved"
            )
        }
    }

    private func uploadForTransfer(_ file: URL, as format: TransferFormat, timeout: Duration) async throws -> String {
        let data = try await upload("POST", "/blobs", mediaType: format.mediaType, from: file, timeout: timeout)
        guard let blob = try? JSONDecoder().decode(UploadedBlob.self, from: data) else {
            throw MarfaError.decoding(message: "the server answered the upload without a blob hash")
        }
        return blob.hash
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
