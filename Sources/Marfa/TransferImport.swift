import Foundation
internal import MarfaCore
import Synchronization

/// A file read once, ready to be planned as an import more than once.
public struct ImportFile: Sendable {
    public let format: TransferFormat
    public let summary: FileSummary
    let file: TransferFile

    /// Reads the file at `url`, in `format` or, with `nil`, the format its extension names.
    ///
    /// Throws `invalid` for an extension no transfer reads, with no format given, and `io` for a file that cannot be
    /// read. The core refuses a file past its size limits, with no header row, with an empty or repeated header, not
    /// valid in its encoding, or a workbook with several sheets and no `options.sheet`.
    public init(contentsOf url: URL, format: TransferFormat? = nil, options: FileReadOptions = FileReadOptions())
        async throws(MarfaError)
    {
        guard let format = format ?? TransferFormat(fileExtension: url.pathExtension) else {
            throw .invalid(message: "\(url.lastPathComponent) names no format a transfer reads; give the format")
        }
        let read = MarfaCore.FileReadOptions(encoding: options.encoding, sheet: options.sheet)
        let core = format.core
        let file = try await transferCall {
            let bytes: Data
            do {
                bytes = try Data(contentsOf: url, options: .mappedIfSafe)
            } catch {
                throw MarfaError.io(
                    message: "\(url.lastPathComponent) could not be read: \(error.localizedDescription)")
            }
            return try TransferFile.read(bytes: bytes, format: core, options: read)
        }
        self.format = format
        self.summary = FileSummary(file.summary())
        self.file = file
    }
}

extension Server {
    /// Reads Marfa for what importing `file` into `target` would do, and saves nothing.
    ///
    /// The result's ``PreparedImport/preview`` is true as of this call: ``PreparedImport/confirm()`` writes against
    /// it, and leaves a record that changed since as it is. A cancellation or a failed request throws, with nothing
    /// saved. `requestTimeout` limits each request.
    ///
    /// Throws `invalid` for an item id, table name or type that is not a path name, and for a table the item does not
    /// hold; `notFound` for an item or type the server does not have.
    ///
    /// The core refuses `options` that cannot work for the whole file, such as an unknown field, a header no field
    /// matches, or an import of items with no `name` or with neither `matchKey` nor `matchID`. A record that cannot be
    /// written is refused alone and shows in the preview.
    public func prepareImport(
        _ file: ImportFile, to target: ImportTarget, options: ImportOptions = ImportOptions(),
        requestTimeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> PreparedImport {
        try await prepareImport(
            file, to: target, options: options, requestTimeout: requestTimeout,
            pause: { try await Task.sleep(for: $0) })
    }

    package func prepareImport(
        _ file: ImportFile, to target: ImportTarget, options: ImportOptions, requestTimeout: Duration,
        pause: @escaping @Sendable (Duration) async throws -> Void
    ) async throws(MarfaError) -> PreparedImport {
        let definition: MarfaCore.ImportTarget
        switch target {
        case .items(let type):
            try pathPiece(type, "the type")
            definition = .items(typeId: type, fields: try await typeFields(of: type, timeout: requestTimeout).core)
        case .rows(let item, let table):
            try pathPiece(item, "the item id")
            try pathPiece(table, "the table name")
            definition = .rows(
                itemId: item, table: table,
                columns: try await tableColumns(of: item, in: table, timeout: requestTimeout).core)
        }
        let core = options.core
        let transfer = file.file
        let machine = try await transferCall {
            try transfer.beginImport(target: definition, options: core, apply: false)
        }
        let driver = ImportDriver(machine: machine, server: self, timeout: requestTimeout, pause: pause)
        let first = try await transferCall { try machine.start() }
        let ended = try await driver.run(from: first)
        if let cause = ended.cause { throw cause }
        if let stopped = ended.report.stopped { throw .invalid(message: stopped) }
        guard let shown = try await transferCall({ try machine.preview() }) else {
            throw .fault(message: "the import ended with no preview")
        }
        let routes = machine.routing().map(ColumnRoute.init)
        return PreparedImport(
            preview: TransferPreview(shown), routing: routes, driver: driver)
    }
}

/// An import previewed and waiting for its confirmation.
public final class PreparedImport: Sendable {
    public let preview: TransferPreview
    /// Where each header of the file goes, with the person's choices applied.
    public let routing: [ColumnRoute]
    private let driver: ImportDriver
    private let confirmed = Mutex(false)

    init(preview: TransferPreview, routing: [ColumnRoute], driver: ImportDriver) {
        self.preview = preview
        self.routing = routing
        self.driver = driver
    }

    /// Writes what the preview showed, and answers what came of it.
    ///
    /// A cancellation, a failed request or a refusal that ends the import does not throw: it ends the run with a report
    /// that says every record's place, and ``TransferReport/cause`` holds the error. A record sent whose outcome is
    /// unknown is in ``TransferReport/unsettled``; check Marfa before importing again, or import again with a match
    /// key, which finds the records already saved and leaves them as they are.
    ///
    /// Throws `invalid` where the import was already confirmed, and `fault` where the core's machine ended with an
    /// error that left no report. After a `fault`, treat any write already sent as unknown and check Marfa before
    /// importing again.
    public func confirm() async throws(MarfaError) -> TransferReport {
        let first = confirmed.withLock { held -> Bool in
            defer { held = true }
            return !held
        }
        guard first else { throw .invalid(message: "this import was already confirmed") }
        let machine = driver.machine
        let step = try await transferCall { try machine.confirm() }
        let ended = try await driver.run(from: step)
        return TransferReport(ended.report, cause: ended.cause)
    }
}

struct ImportDriver: Sendable {
    struct Ended {
        let report: MarfaCore.TransferReport
        let cause: MarfaError?
    }

    let machine: ImportMachine
    let server: Server
    let timeout: Duration
    let pause: @Sendable (Duration) async throws -> Void

    // The machine says which request to make next and is given the answer. A canceled task starts no request, and one
    // canceled in flight has no answer, so the machine reports its records as unsettled.
    func run(from first: TransferStep) async throws(MarfaError) -> Ended {
        var step = first
        while true {
            let request: TransferRequest
            switch step {
            case .done(let report): return Ended(report: report, cause: nil)
            case .send(let next): request = next
            }
            if Task.isCancelled { return try await unsent(canceled, Self.stoppedText) }
            if request.delaySeconds > 0 {
                do {
                    try await pause(.seconds(request.delaySeconds))
                } catch {
                    return try await unsent(canceled, Self.stoppedText)
                }
            }
            switch await answer(request) {
            case .answered(let answer):
                step = try await transferCall { [machine] in try machine.feed(answer: answer) }
            case .refused(let answer, let error):
                return try await ending(by: answer, error)
            case .failed(let error):
                return try await ending(by: .lost, error)
            case .notSent(let error):
                return try await unsent(error, "The import ended early: \(error.message)")
            case .canceledInFlight(let error):
                let report = try await transferCall { [machine] in
                    try machine.interrupt(message: Self.stoppedText)
                }
                return Ended(report: report, cause: error)
            }
        }
    }

    private static let stoppedText =
        "Stopped before it finished. What was saved before it stands, and the rest was not sent."

    private var canceled: MarfaError { .canceled(message: "the import was canceled") }

    // The answer is given to the machine, so a write it refused is recorded as refused, and then the batches after it
    // are never sent.
    private func ending(by answer: TransferAnswer, _ error: MarfaError) async throws(MarfaError) -> Ended {
        let next = try await transferCall { [machine] in try machine.feed(answer: answer) }
        if case .done(let report) = next { return Ended(report: report, cause: error) }
        return try await unsent(error, "The import ended early: \(error.message)")
    }

    private func unsent(_ cause: MarfaError, _ message: String) async throws(MarfaError) -> Ended {
        let report = try await transferCall { [machine] in try machine.interruptUnsent(message: message) }
        return Ended(report: report, cause: cause)
    }

    enum Outcome {
        case answered(TransferAnswer)
        case refused(TransferAnswer, MarfaError)
        case failed(MarfaError)
        case notSent(MarfaError)
        case canceledInFlight(MarfaError)
    }

    // A connection that fails is an answer that did not come, and the machine decides what that means for the records.
    private func answer(_ request: TransferRequest) async -> Outcome {
        let path: String
        do {
            path = try Self.path(of: request.path)
        } catch {
            return .notSent(error)
        }
        var headers: [String: String] = [:]
        if let key = request.idempotencyKey { headers["Idempotency-Key"] = key }
        let method =
            switch request.method {
            case .get: "GET"
            case .post: "POST"
            case .patch: "PATCH"
            case .delete: "DELETE"
            }
        do throws(MarfaError) {
            let reply = try await server.answered(
                method, path, query: request.query.map { URLQueryItem(name: $0.name, value: $0.value) },
                headers: headers, body: request.body.map { Data($0.utf8) }, timeout: timeout)
            return .answered(
                .reply(
                    status: reply.status,
                    body: reply.data.isEmpty ? "null" : String(decoding: reply.data, as: UTF8.self),
                    retryAfterSeconds: reply.retryAfterSeconds))
        } catch {
            return Self.outcome(for: error)
        }
    }

    static func outcome(for error: MarfaError) -> Outcome {
        switch error {
        case .network: .answered(.lost)
        case .canceled: .canceledInFlight(error)
        case .signedOut, .noKeychain, .invalid, .renewalRefused, .contractMismatch(_, _, _, writeSent: false, _, _):
            .notSent(error)
        case .unauthorized(let code, let message, _): .refused(refusal(401, code, message), error)
        case .forbidden(let code, let message, _): .refused(refusal(403, code, message), error)
        case .appSignInRequired(let message, _): .refused(refusal(403, "app_sign_in_required", message), error)
        default: .failed(error)
        }
    }

    private static func refusal(_ status: UInt16, _ code: String, _ message: String) -> TransferAnswer {
        let body: JSONValue = .object(["error": .object(["code": .string(code), "message": .string(message)])])
        return .reply(status: status, body: (try? body.json()) ?? "null", retryAfterSeconds: nil)
    }

    // The machine writes a record's id into a path as it stands, so each segment is encoded here.
    private static func path(of path: String) throws(MarfaError) -> String {
        var encoded: [String] = []
        for segment in path.split(separator: "/", omittingEmptySubsequences: false).dropFirst() {
            guard segment != ".", segment != ".." else {
                throw .invalid(message: "a request named a path with a dot segment, so it was not sent")
            }
            encoded.append(Server.segment(String(segment)))
        }
        return "/" + encoded.joined(separator: "/")
    }
}
