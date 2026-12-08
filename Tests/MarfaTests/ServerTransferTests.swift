import Foundation
import Synchronization
import Testing

@testable import Marfa
@testable import MarfaAPI

private func prepare(
    _ script: TransferScript, file: URL, target: ImportTarget = .items(type: "note", name: "sheet"),
    options: ImportOptions = .init(), onUpdate: TransferUpdate? = nil
) async throws -> PreparedImport {
    let pauses = script.pauses
    return try await script.server().prepareImport(
        file: file, to: target, format: nil, options: options, requestTimeout: .seconds(5),
        sleep: { pauses.record($0) }, onUpdate: onUpdate)
}

private func exporting(
    _ script: TransferScript, to destination: URL, onUpdate: TransferUpdate? = nil
) async throws -> Components.Schemas.TransferExportReport {
    let pauses = script.pauses
    return try await script.server().export(
        .init(format: .csv, _type: "note"), to: destination, requestTimeout: .seconds(5),
        sleep: { pauses.record($0) }, onUpdate: onUpdate)
}

// Prepares an import, confirms it in a task and cancels that task once `ready` holds.
private func cancelConfirm(
    _ script: TransferScript, sleep: @escaping @Sendable (Duration) async throws -> Void,
    once ready: @escaping @Sendable () -> Bool
) async throws -> (any Error)? {
    let prepared = try await script.server().prepareImport(
        file: try transferFile("n.csv", "a\n1\n"), to: .items(type: "note", name: "sheet"), format: nil,
        options: .init(), requestTimeout: .seconds(5), sleep: sleep, onUpdate: nil)
    let task = Task { try await prepared.confirm() }
    while !ready() { try await Task.sleep(for: .milliseconds(10)) }
    task.cancel()
    return await failure { try await task.value }
}

private func failure(_ call: () async throws -> some Any) async -> (any Error)? {
    do {
        _ = try await call()
        return nil
    } catch {
        return error
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ServerTransferTests {
    @Test func anImportUploadsTheFileStartsWithoutConfirmAndReturnsThePreview() async throws {
        let script = TransferScript()
        let file = try transferFile("notes.csv", "a,b\n1,2\n")
        let options = ImportOptions(
            sheet: "S", map: ["a": "title"], skip: ["b"], matchKey: "a", kinds: ["a": "text"], clearBlanks: true,
            dateFormats: ["d": "DD/MM/YYYY"], timeZone: "Europe/London", links: ["a=refs:note"])

        let prepared = try await prepare(script, file: file, options: options)

        #expect(prepared.id == transferID)
        #expect(prepared.preview.counts.new == 2)
        let upload = try #require(script.scripted.requests(to: "/blobs").first)
        #expect(upload.body == Data("a,b\n1,2\n".utf8))
        #expect(upload.headers["Content-Type"] == "text/csv")
        let start = try #require(script.scripted.requests(to: "/transfers").first)
        #expect(start.headers["Idempotency-Key"]?.isEmpty == false)
        let sent = try #require(start.json["import"] as? [String: Any])
        #expect(sent["blob"] as? String == "sha256-abc")
        #expect(sent["format"] as? String == "csv")
        #expect(sent["type"] as? String == "note" && sent["name"] as? String == "sheet")
        #expect(sent["confirm"] == nil)
        #expect(sent["sheet"] as? String == "S" && sent["match_key"] as? String == "a")
        #expect(sent["blanks"] as? String == "clear" && sent["time_zone"] as? String == "Europe/London")
        #expect((sent["map"] as? [String: String]) == ["a": "title"] && (sent["skip"] as? [String]) == ["b"])
        #expect((sent["kinds"] as? [String: String]) == ["a": "text"])
        #expect((sent["date_formats"] as? [String: String]) == ["d": "DD/MM/YYYY"])
        #expect((sent["links"] as? [String]) == ["a=refs:note"])
        #expect(script.confirms.isEmpty)
    }

    @Test func rowsAndNewTableTargetsReachTheServer() async throws {
        let rows = TransferScript()
        _ = try await prepare(
            rows, file: try transferFile("r.tsv", "a\n1\n"), target: .rows(item: "item-1", table: "wines"))
        let sentRows = try #require(rows.scripted.requests(to: "/transfers").first?.json["import"] as? [String: Any])
        #expect(sentRows["item"] as? String == "item-1" && sentRows["table"] as? String == "wines")
        #expect(sentRows["format"] as? String == "tsv")

        let table = TransferScript()
        _ = try await prepare(
            table, file: try transferFile("t.xlsx", "x"), target: .newTable(title: "Cellar"))
        let sentTable = try #require(table.scripted.requests(to: "/transfers").first?.json["import"] as? [String: Any])
        #expect(sentTable["new_table"] as? String == "Cellar" && sentTable["format"] as? String == "xlsx")
    }

    @Test func aSlowServerIsPolledWithGrowingPausesUntilThePreview() async throws {
        let script = TransferScript(reading: 5)
        let prepared = try await prepare(script, file: try transferFile("n.csv", "a\n1\n"))

        #expect(prepared.transfer.phase == .previewed)
        #expect(script.reads == 6)
        let pauses = script.pauses.all
        #expect(pauses.count == 5)
        #expect(pauses == pauses.sorted() && pauses.first == .milliseconds(100) && pauses.last == .milliseconds(1500))
        #expect(script.starts == 1)
    }

    @Test func confirmingWritesAndReturnsTheReport() async throws {
        let script = TransferScript(reading: 1)
        let prepared = try await prepare(script, file: try transferFile("n.csv", "a\n1\n"))
        let phases = Phases()

        let report = try await prepared.confirm { phases.add($0.phase) }

        #expect(report.created == 2 && report.saved && report.complete)
        #expect(script.confirms.count == 1)
        #expect(phases.all.last == .completed)
        #expect(script.starts == 1)
    }

    @Test func aPollThatFailsOnceIsReadAgainAndNeverStartedAgain() async throws {
        let script = TransferScript(override: { $0 == 1 ? .failure(.networkConnectionLost) : nil })

        let prepared = try await prepare(script, file: try transferFile("n.csv", "a\n1\n"))

        #expect(prepared.transfer.phase == .previewed)
        #expect(script.reads == 2)
        #expect(script.starts == 1)
        #expect(script.scripted.requests(to: "/blobs").count == 1)
        #expect(script.pauses.all.count == 1)
    }

    @Test func aRateLimitIsWaitedOutAsAskedWhenItIsShort() async throws {
        let script = TransferScript(override: {
            $0 == 1 ? transferRefusal(429, "rate_limited", ["Retry-After": "2"]) : nil
        })

        _ = try await prepare(script, file: try transferFile("n.csv", "a\n1\n"))

        #expect(script.pauses.all == [.seconds(2)])
        #expect(script.starts == 1)
    }

    @Test func aHugeRetryAfterIsNotSleptAndTheErrorKeepsTheID() async throws {
        let script = TransferScript(override: { _ in transferRefusal(429, "rate_limited", ["Retry-After": "86400"]) })

        let error = await failure { try await prepare(script, file: try transferFile("n.csv", "a\n1\n")) }

        let thrown = try #require(error as? TransferFailure)
        #expect(thrown.id == transferID && thrown.kind == .request)
        guard case .rateLimited(_, _, let seconds, _)? = thrown.cause else {
            Issue.record("expected a rate limit, got \(String(describing: thrown.cause))")
            return
        }
        #expect(seconds == 86400)
        #expect(script.pauses.all.isEmpty)
        #expect(script.starts == 1)
        #expect(script.reads == 1)
    }

    @Test func anUnavailableServerWithAShortRetryAfterIsWaitedOut() async throws {
        let script = TransferScript(override: {
            $0 == 1 ? transferRefusal(503, "unavailable", ["Retry-After": "3"]) : nil
        })

        _ = try await prepare(script, file: try transferFile("n.csv", "a\n1\n"))

        #expect(script.pauses.all == [.seconds(3)])
    }

    @Test func anUnavailableAnswerNamingNoContractKeepsItsRetryAfter() async throws {
        let script = TransferScript(override: {
            $0 == 1 ? .raw(503, Data("busy".utf8), headers: ["Retry-After": "3"]) : nil
        })

        _ = try await prepare(script, file: try transferFile("n.csv", "a\n1\n"))

        #expect(script.pauses.all == [.seconds(3)])
        #expect(script.starts == 1)
    }

    @Test func aTransferThatEndsFailedThrowsItsCodeAndMessage() async throws {
        let script = TransferScript(ending: "failed")

        let error = await failure {
            let prepared = try await prepare(script, file: try transferFile("n.csv", "a\n1\n"))
            return try await prepared.confirm()
        }

        let thrown = try #require(error as? TransferFailure)
        #expect(thrown.kind == .failed && thrown.id == transferID)
        #expect(thrown.code == "transfer_unreadable" && thrown.message == "The file could not be read.")
        #expect(thrown.transfer?.phase == .failed)
    }

    @Test func aTransferThatEndsExpiredThrowsItsCodeAndMessage() async throws {
        let script = TransferScript(ending: "expired")

        let error = await failure {
            let prepared = try await prepare(script, file: try transferFile("n.csv", "a\n1\n"))
            return try await prepared.confirm()
        }

        let thrown = try #require(error as? TransferFailure)
        #expect(thrown.kind == .expired && thrown.code == "transfer_expired")
        #expect(thrown.message == "Nobody confirmed the preview.")
    }

    @Test func anImportWhoseRecordsWereAllRefusedEndsCompletedWithThemInTheReport() async throws {
        let refused =
            emptyReport
            .replacingOccurrences(of: #""created":2"#, with: #""created":0"#)
            .replacingOccurrences(of: #""saved":true"#, with: #""saved":false"#)
            .replacingOccurrences(
                of: #""refused":[]"#,
                with: #""refused":[{"position":"row 2","reasons":[]},{"position":"row 3","reasons":[]}]"#)
        let script = TransferScript(report: refused)
        let prepared = try await prepare(script, file: try transferFile("n.csv", "a\n1\n"))

        let report = try await prepared.confirm()

        #expect(report.refused.map(\.position) == ["row 2", "row 3"])
        #expect(report.created == 0)
    }

    @Test func cancelBeforeConfirmCancelsTheTransferAndWritesNothing() async throws {
        let script = TransferScript()
        let prepared = try await prepare(script, file: try transferFile("n.csv", "a\n1\n"))

        try await prepared.cancel()

        #expect(script.canceled.count == 1)
        #expect(script.confirms.isEmpty)
    }

    @Test func cancellingTheTaskMidPollCancelsTheTransferOnTheServer() async throws {
        let script = TransferScript(reading: 1_000_000)
        let server = try script.server()
        let file = try transferFile("n.csv", "a\n1\n")
        let task = Task {
            try await server.prepareImport(
                file: file, to: .items(type: "note", name: "sheet"), format: nil, options: .init(),
                requestTimeout: .seconds(5), sleep: { try await Task.sleep(for: $0) }, onUpdate: nil)
        }
        while script.reads < 2 { try await Task.sleep(for: .milliseconds(10)) }

        task.cancel()
        let error = await failure { try await task.value }

        #expect(error is CancellationError, "\(String(describing: error))")
        #expect(script.canceled.count == 1)
    }

    @Test func aCancelThatFailsThrowsAFailureWithTheIDAndIsTriedOnce() async throws {
        let script = TransferScript(reading: 1_000_000, cancelReply: transferRefusal(500, "internal"))
        let server = try script.server()
        let file = try transferFile("n.csv", "a\n1\n")
        let task = Task {
            try await server.prepareImport(
                file: file, to: .items(type: "note", name: "sheet"), format: nil, options: .init(),
                requestTimeout: .seconds(5), sleep: { try await Task.sleep(for: $0) }, onUpdate: nil)
        }
        while script.reads < 2 { try await Task.sleep(for: .milliseconds(10)) }

        task.cancel()
        let error = await failure { try await task.value }

        let thrown = try #require(error as? TransferFailure, "\(String(describing: error))")
        #expect(thrown.id == transferID && thrown.kind == .request && thrown.code == "cancel_failed")
        #expect(script.canceled.count == 1)
    }

    @Test func aTaskCanceledAsThePreviewArrivesCancelsTheTransfer() async throws {
        let script = TransferScript()
        let server = try script.server()
        let file = try transferFile("n.csv", "a\n1\n")

        let error = await failure {
            try await server.prepareImport(
                file: file, to: .items(type: "note", name: "sheet"), format: nil, options: .init(),
                requestTimeout: .seconds(5), sleep: { _ in },
                onUpdate: { transfer in
                    if transfer.phase == .previewed { withUnsafeCurrentTask { $0?.cancel() } }
                })
        }

        #expect(error is CancellationError, "\(String(describing: error))")
        #expect(script.canceled.count == 1)
    }

    @Test func cancellingTheTaskWhileTheConfirmIsInFlightCancelsTheTransfer() async throws {
        let script = TransferScript(confirmOverride: { _ in .silence })

        let error = try await cancelConfirm(script, sleep: { _ in }, once: { script.confirms.count == 1 })

        #expect(error is CancellationError, "\(String(describing: error))")
        #expect(script.canceled.count == 1)
        #expect(script.confirms.count == 1)
    }

    @Test func cancellingTheTaskWhileAFailedConfirmWaitsCancelsTheTransfer() async throws {
        let script = TransferScript(confirmOverride: { _ in .failure(.networkConnectionLost) })
        let pauses = script.pauses

        // The wait is long, so the cancel lands in it and never in a second confirm.
        let error = try await cancelConfirm(
            script,
            sleep: {
                pauses.record($0)
                try await Task.sleep(for: .seconds(60))
            },
            once: { pauses.all.count == 1 })

        #expect(error is CancellationError, "\(String(describing: error))")
        #expect(script.canceled.count == 1)
        #expect(script.confirms.count == 1)
    }

    @Test func cancellingTheTaskWhileAFailedConfirmReadsThePhaseCancelsTheTransfer() async throws {
        let script = TransferScript(
            confirmOverride: { $0 == 1 ? .failure(.networkConnectionLost) : nil },
            override: { $0 == 2 ? .silence : nil })

        let error = try await cancelConfirm(script, sleep: { _ in }, once: { script.reads == 2 })

        #expect(error is CancellationError, "\(String(describing: error))")
        #expect(script.canceled.count == 1)
        #expect(script.confirms.count == 1)
    }

    @Test func aCancelThatFailsDuringTheConfirmThrowsAFailureWithTheID() async throws {
        let script = TransferScript(cancelReply: transferRefusal(500, "internal"), confirmOverride: { _ in .silence })

        let error = try await cancelConfirm(script, sleep: { _ in }, once: { script.confirms.count == 1 })

        let thrown = try #require(error as? TransferFailure, "\(String(describing: error))")
        #expect(thrown.id == transferID && thrown.code == "cancel_failed")
        #expect(script.canceled.count == 1)
    }

    @Test func anUnsupportedExtensionIsRefusedBeforeAnythingIsSent() async throws {
        let script = TransferScript()

        let error = await failure { try await prepare(script, file: try transferFile("notes.pdf", "x")) }

        guard case .invalid(let message)? = error as? MarfaError else {
            Issue.record("expected invalid, got \(String(describing: error))")
            return
        }
        #expect(message.contains("pdf"))
        #expect(script.scripted.requests.isEmpty)
    }

    @Test func anExportWritesTheFileAndReturnsTheReport() async throws {
        let data = Data("a,b\n1,2\n".utf8)
        let script = TransferScript(kind: "export", report: exportReport(size: data.count), served: data)
        let destination = try transferFolder().appendingPathComponent("out.csv")

        let report = try await exporting(script, to: destination)

        #expect(report.records == 2)
        #expect(try Data(contentsOf: destination) == data)
        let sent = try #require(script.scripted.requests(to: "/transfers").first?.json["export"] as? [String: Any])
        #expect(sent["format"] as? String == "csv" && sent["type"] as? String == "note")
    }

    @Test func aDroppedDownloadIsFetchedAgainAndTheExportIsNotStartedAgain() async throws {
        let data = Data("a,b\n1,2\n".utf8)
        let script = TransferScript(
            kind: "export", report: exportReport(size: data.count), served: data,
            fileOverride: { $0 == 1 ? .failure(.networkConnectionLost) : nil })
        let destination = try transferFolder().appendingPathComponent("out.csv")

        let report = try await exporting(script, to: destination)

        #expect(report.records == 2)
        #expect(try Data(contentsOf: destination) == data)
        #expect(script.downloads == 2 && script.starts == 1)
        #expect(script.pauses.all == [.milliseconds(100)])
    }

    @Test func aDownloadCutShortLeavesTheDestinationAsItWasAndKeepsTheID() async throws {
        let full = Data("a,b\n1,2\n3,4\n".utf8)
        let cut = ScriptedAuthServer.Reply.raw(
            200, full.prefix(5), headers: transferContract.merging(["Content-Type": "text/csv"]) { $1 })
        let script = TransferScript(
            kind: "export", report: exportReport(size: full.count), served: full,
            fileOverride: { $0 == 1 ? cut : transferRefusal(404, "not_found") })
        let folder = try transferFolder()
        let destination = folder.appendingPathComponent("out.csv")
        try Data("old".utf8).write(to: destination)

        let error = await failure { try await exporting(script, to: destination) }

        let thrown = try #require(error as? TransferFailure)
        #expect(thrown.id == transferID && thrown.kind == .request)
        #expect(thrown.transfer?.report?.value2?.records == 2)
        #expect(script.downloads == 2)
        #expect(try Data(contentsOf: destination) == Data("old".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["out.csv"])
    }

    @Test func cancellingTheTaskDuringTheDownloadKeepsTheIDAndTheReport() async throws {
        let script = TransferScript(kind: "export", report: exportReport(size: 8), fileOverride: { _ in .silence })
        let destination = try transferFolder().appendingPathComponent("out.csv")
        let task = Task { try await exporting(script, to: destination) }
        while script.downloads < 1 { try await Task.sleep(for: .milliseconds(10)) }

        task.cancel()
        let error = await failure { try await task.value }

        let thrown = try #require(error as? TransferFailure, "\(String(describing: error))")
        #expect(thrown.id == transferID && thrown.kind == .request)
        guard case .canceled? = thrown.cause else {
            Issue.record("expected a canceled request, got \(String(describing: thrown.cause))")
            return
        }
        #expect(thrown.transfer?.report?.value2?.records == 2)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func aCompletedExportIsDownloadedByID() async throws {
        let data = Data("a,b\n1,2\n".utf8)
        let script = TransferScript(kind: "export", report: exportReport(size: data.count), served: data)
        let destination = try transferFolder().appendingPathComponent("again.csv")

        let report = try await script.server().downloadExport(transferID, to: destination)

        #expect(report.records == 2)
        #expect(try Data(contentsOf: destination) == data)
        #expect(script.scripted.requests(to: "/transfers").isEmpty)
    }

    @Test func aDownloadByIDOfAnExportStillRunningIsRefusedWithTheID() async throws {
        let script = TransferScript(kind: "export", reading: 1_000_000)
        let destination = try transferFolder().appendingPathComponent("again.csv")

        let error = await failure { try await script.server().downloadExport(transferID, to: destination) }

        let thrown = try #require(error as? TransferFailure)
        #expect(thrown.id == transferID && thrown.kind == .unexpected)
        #expect(script.downloads == 0)
    }

    @Test func anExportThatFailsOnTheServerLeavesNoFile() async throws {
        let script = TransferScript(kind: "export", ending: "failed")
        let folder = try transferFolder()
        let destination = folder.appendingPathComponent("out.csv")

        let error = await failure { try await exporting(script, to: destination) }

        #expect((error as? TransferFailure)?.kind == .failed)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func anExportToAnUnsupportedFormatOrAMissingFolderIsRefusedBeforeTheServer() async throws {
        let script = TransferScript(kind: "export")
        let server = try script.server()
        let folder = try transferFolder()

        let workbook = await failure {
            try await server.exportItems(.type("note"), to: folder.appendingPathComponent("out.xlsx"))
        }
        let missing = await failure {
            try await server.exportItems(
                .type("note"), to: folder.appendingPathComponent("gone").appendingPathComponent("out.csv"))
        }

        #expect(workbook is MarfaError && missing is MarfaError)
        #expect(script.scripted.requests.isEmpty)
    }

    @Test func aTransferCanBeReadAndCanceledByIDAfterAFailure() async throws {
        let script = TransferScript()
        let server = try script.server()

        let read = try await server.transfer(transferID)
        let canceled = try await server.cancelTransfer(transferID)

        #expect(read.id == transferID)
        #expect(canceled.phase == .canceled)
    }

    @Test(arguments: [
        ("csv", TransferFormat.csv), ("TSV", .tsv), ("json", .json), ("ndjson", .jsonLines), ("jsonl", .jsonLines),
        ("xlsx", .xlsx),
    ])
    func aFormatComesFromTheExtension(name: String, format: TransferFormat) {
        #expect(TransferFormat(fileExtension: name) == format)
        #expect(TransferFormat(fileExtension: "pdf") == nil)
    }
}

private final class Phases: Sendable {
    private let held = Mutex<[Components.Schemas.TransferPhase]>([])
    var all: [Components.Schemas.TransferPhase] { held.withLock { $0 } }
    func add(_ phase: Components.Schemas.TransferPhase) { held.withLock { $0.append(phase) } }
}
