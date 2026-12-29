import Foundation
import Synchronization
import Testing

@testable import Marfa
@testable import MarfaAPI

private func prepare(
    _ script: TransferScript, file: URL, target: ImportTarget = .items(type: "note", name: "sheet"),
    options: ImportOptions = .init(), clock: (any TransferClock)? = nil, onUpdate: TransferUpdate? = nil
) async throws -> PreparedImport {
    try await script.server().prepareImport(
        file: file, to: target, format: nil, options: options, requestTimeout: .seconds(5),
        clock: clock ?? script.clock, onUpdate: onUpdate)
}

private func exporting(
    _ script: TransferScript, to destination: URL, clock: (any TransferClock)? = nil, onUpdate: TransferUpdate? = nil
) async throws -> Components.Schemas.TransferExportReport {
    try await script.server().export(
        .init(format: .csv, _type: "note"), to: destination, requestTimeout: .seconds(5),
        clock: clock ?? script.clock, onUpdate: onUpdate)
}

private func sparseFile(_ url: URL, bytes: UInt64) throws {
    #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.truncate(atOffset: bytes)
}

private func sheetFile() throws -> URL { try transferFile("n.csv", "a\n1\n") }

// Prepares an import, confirms it in a task and cancels that task once `ready` holds.
private func cancelConfirm(
    _ script: TransferScript, clock: (any TransferClock)? = nil, once ready: @escaping @Sendable () -> Bool
) async throws -> Result<Components.Schemas.TransferReport, any Error> {
    let prepared = try await prepare(script, file: try sheetFile(), clock: clock)
    let task = Task { try await prepared.confirm() }
    while !ready() { try await Task.sleep(for: .milliseconds(10)) }
    task.cancel()
    return await task.result
}

// Prepares an import in a task that waits on a transfer that never leaves `reading`, and cancels it after two reads.
private func cancelPrepare(
    _ script: TransferScript, clock: any TransferClock = .continuous
) async throws -> Result<PreparedImport, any Error> {
    let server = try script.server()
    let file = try sheetFile()
    let task = Task {
        try await server.prepareImport(
            file: file, to: .items(type: "note", name: "sheet"), format: nil, options: .init(),
            requestTimeout: .seconds(5), clock: clock, onUpdate: nil)
    }
    while script.reads < 2 { try await Task.sleep(for: .milliseconds(10)) }
    task.cancel()
    return await task.result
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

    @Test func aFileOverSixtyFourMebibytesIsRefusedBeforeAnythingIsSent() async throws {
        let script = TransferScript()
        let file = try transferFolder().appendingPathComponent("big.csv")
        try sparseFile(file, bytes: 64 * 1024 * 1024 + 1)

        let error = await failure { try await prepare(script, file: file) }

        guard case .invalid(let message)? = error as? MarfaError else {
            Issue.record("expected an invalid refusal, got \(String(describing: error))")
            return
        }
        #expect(message.contains("67108865") && message.contains("67108864") && message.contains("nothing was sent"))
        #expect(script.scripted.requests.isEmpty)
    }

    @Test func aFileOfExactlySixtyFourMebibytesIsUploaded() async throws {
        let script = TransferScript()
        let file = try transferFolder().appendingPathComponent("edge.csv")
        try sparseFile(file, bytes: 64 * 1024 * 1024)

        let prepared = try await prepare(script, file: file)

        #expect(prepared.id == transferID)
        #expect(script.scripted.requests(to: "/blobs").count == 1)
    }

    @Test func aLinkIsMeasuredByTheFileItNames() async throws {
        let folder = try transferFolder()
        let big = folder.appendingPathComponent("big-target.csv")
        try sparseFile(big, bytes: 64 * 1024 * 1024 + 1)
        let edge = folder.appendingPathComponent("edge-target.csv")
        try sparseFile(edge, bytes: 64 * 1024 * 1024)
        let overLink = folder.appendingPathComponent("over.csv")
        try FileManager.default.createSymbolicLink(atPath: overLink.path, withDestinationPath: "big-target.csv")
        let edgeLink = folder.appendingPathComponent("edge.csv")
        try FileManager.default.createSymbolicLink(atPath: edgeLink.path, withDestinationPath: "edge-target.csv")

        let refused = TransferScript()
        let error = await failure { try await prepare(refused, file: overLink) }
        guard case .invalid? = error as? MarfaError else {
            Issue.record("expected an invalid refusal, got \(String(describing: error))")
            return
        }
        #expect(refused.scripted.requests.isEmpty)

        // The witness: a link to a file the limit allows is uploaded.
        let sent = TransferScript()
        _ = try await prepare(sent, file: edgeLink)
        #expect(sent.scripted.requests(to: "/blobs").count == 1)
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
        let pauses = script.clock.pauses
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
        let script = TransferScript(override: { reads, _ in reads == 1 ? .failure(.networkConnectionLost) : nil })

        let prepared = try await prepare(script, file: try transferFile("n.csv", "a\n1\n"))

        #expect(prepared.transfer.phase == .previewed)
        #expect(script.reads == 2)
        #expect(script.starts == 1)
        #expect(script.scripted.requests(to: "/blobs").count == 1)
        #expect(script.clock.pauses.count == 1)
    }

    @Test func aRateLimitIsWaitedOutAsAskedWhenItIsShort() async throws {
        let script = TransferScript(override: { reads, _ in
            reads == 1 ? transferRefusal(429, "rate_limited", ["Retry-After": "2"]) : nil
        })

        _ = try await prepare(script, file: try transferFile("n.csv", "a\n1\n"))

        #expect(script.clock.pauses == [.seconds(2)])
        #expect(script.starts == 1)
    }

    @Test func aHugeRetryAfterIsNotSleptAndTheErrorKeepsTheID() async throws {
        let script = TransferScript(override: { _, _ in transferRefusal(429, "rate_limited", ["Retry-After": "86400"]) }
        )

        let error = await failure { try await prepare(script, file: try transferFile("n.csv", "a\n1\n")) }

        let thrown = try #require(error as? TransferFailure)
        #expect(thrown.id == transferID && thrown.kind == .request)
        guard case .rateLimited(_, _, let seconds, _)? = thrown.cause else {
            Issue.record("expected a rate limit, got \(String(describing: thrown.cause))")
            return
        }
        #expect(seconds == 86400)
        #expect(script.clock.pauses.isEmpty)
        #expect(script.starts == 1)
        #expect(script.reads == 1)
    }

    @Test func anUnavailableServerWithAShortRetryAfterIsWaitedOut() async throws {
        let script = TransferScript(override: { reads, _ in
            reads == 1 ? transferRefusal(503, "unavailable", ["Retry-After": "3"]) : nil
        })

        _ = try await prepare(script, file: try transferFile("n.csv", "a\n1\n"))

        #expect(script.clock.pauses == [.seconds(3)])
    }

    @Test func anUnavailableAnswerNamingNoContractKeepsItsRetryAfter() async throws {
        let script = TransferScript(override: { reads, _ in
            reads == 1 ? .raw(503, Data("busy".utf8), headers: ["Retry-After": "3"]) : nil
        })

        _ = try await prepare(script, file: try transferFile("n.csv", "a\n1\n"))

        #expect(script.clock.pauses == [.seconds(3)])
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

        #expect((report.refused as [Components.Schemas.TransferRefused]?)?.map(\.position) == ["row 2", "row 3"])
        #expect(report.created == 0)
    }

    @Test func cancelBeforeConfirmCancelsTheTransferAndWritesNothing() async throws {
        let script = TransferScript()
        let prepared = try await prepare(script, file: try transferFile("n.csv", "a\n1\n"))

        try await prepared.cancel()

        #expect(script.canceled.count == 1)
        #expect(script.confirms.isEmpty)
    }

    @Test func cancellingTheTaskDuringPrepareReadingCancelsTheTransferAndThrowsCancellation() async throws {
        let script = TransferScript(reading: 1_000_000)

        let result = try await cancelPrepare(script)

        #expect(throws: CancellationError.self) { try result.get() }
        #expect(script.canceled.count == 1)
    }

    @Test func aTaskCanceledAsThePreviewArrivesCancelsTheTransfer() async throws {
        let script = TransferScript()

        let error = await failure {
            try await prepare(
                script, file: try sheetFile(),
                onUpdate: { transfer in
                    if transfer.phase == .previewed { withUnsafeCurrentTask { $0?.cancel() } }
                })
        }

        #expect(error is CancellationError, "\(String(describing: error))")
        #expect(script.canceled.count == 1)
    }

    @Test func cancellingTheTaskWhileTheConfirmIsInFlightThrowsACanceledFailureWithTheReport() async throws {
        let script = TransferScript(confirmOverride: { _ in .silence })

        let result = try await cancelConfirm(script, once: { script.confirms.count == 1 })

        let thrown = try #require(result.failure as? TransferFailure, "\(result)")
        #expect(thrown.kind == .canceled && thrown.id == transferID)
        #expect(thrown.transfer?.report?.value1?.created == 3)
        #expect((thrown.transfer?.report?.value1?.undo)?.createdItems == ["item-1", "item-2", "item-3"])
        #expect(script.canceled.count == 1 && script.confirms.count == 1)
    }

    @Test func cancellingTheTaskWhileAFailedConfirmWaitsThrowsACanceledFailure() async throws {
        let script = TransferScript(confirmOverride: { _ in .failure(.networkConnectionLost) })
        let clock = StepClock(stall: true)

        let result = try await cancelConfirm(script, clock: clock, once: { clock.pauses.count == 1 })

        let thrown = try #require(result.failure as? TransferFailure, "\(result)")
        #expect(thrown.kind == .canceled)
        #expect(script.canceled.count == 1 && script.confirms.count == 1)
    }

    @Test func cancellingTheTaskWhileAFailedConfirmReadsThePhaseThrowsACanceledFailure() async throws {
        let script = TransferScript(
            confirmOverride: { $0 == 1 ? .failure(.networkConnectionLost) : nil },
            override: { reads, _ in reads == 2 ? .silence : nil })

        let result = try await cancelConfirm(script, once: { script.reads == 2 })

        let thrown = try #require(result.failure as? TransferFailure, "\(result)")
        #expect(thrown.kind == .canceled)
        #expect(script.canceled.count == 1 && script.confirms.count == 1)
    }

    @Test func cancellingTheTaskDuringTheWriteThrowsACanceledFailureWithWhatWasSaved() async throws {
        let script = TransferScript(writingForever: true)

        let result = try await cancelConfirm(script, once: { script.reads >= 3 })

        let thrown = try #require(result.failure as? TransferFailure, "\(result)")
        #expect(thrown.kind == .canceled && thrown.id == transferID)
        let report = try #require(thrown.transfer?.report?.value1)
        #expect(report.created == 3 && (report.undo as Components.Schemas.TransferUndo?)?.createdItems.count == 3)
        #expect(script.canceled.count == 1)
    }

    @Test func aCancelThatTheServerHasNotFinishedIsFollowedUntilTheTransferEnds() async throws {
        let script = TransferScript(writingForever: true, cancelEnds: 2)

        let result = try await cancelConfirm(script, once: { script.reads >= 3 })

        let thrown = try #require(result.failure as? TransferFailure, "\(result)")
        #expect(thrown.kind == .canceled && thrown.transfer?.report?.value1?.created == 3)
        #expect(script.canceled.count == 1)
        #expect(script.readsAfterCancel >= 3)
    }

    @Test func aCancelThatNeverFinishesLeavesACancelUnfinishedFailureWithinTheBudget() async throws {
        let script = TransferScript(writingForever: true, cancelEnds: .max)
        let clock = StepClock()
        let prepared = try await prepare(script, file: try sheetFile(), clock: clock)
        let task = Task { try await prepared.confirm() }
        while script.reads < 3 { try await Task.sleep(for: .milliseconds(10)) }
        let before = clock.now

        task.cancel()
        let result = await task.result

        let thrown = try #require(result.failure as? TransferFailure, "\(result)")
        #expect(thrown.kind == .request && thrown.code == "cancel_unfinished" && thrown.id == transferID)
        #expect(thrown.transfer?.phase == .writing)
        #expect(clock.now - before >= .seconds(120) && script.canceled.count == 1)
    }

    @Test func aCancelIsSentAgainWhileTheServerIsUnavailable() async throws {
        let script = TransferScript(cancelOverride: { cancels, _ in
            cancels <= 2 ? transferRefusal(503, "unavailable") : nil
        })

        let canceled = try await script.server().cancelTransfer(
            transferID, requestTimeout: .seconds(5), clock: script.clock)

        #expect(canceled.transfer?.phase == .canceled)
        #expect(script.canceled.count == 3)
    }

    @Test func aCancelOfATransferThisCredentialStartedIsReadUntilItEndsAndReturnsTheTransfer() async throws {
        let script = TransferScript(writingForever: true, cancelEnds: 2)

        let canceled = try await script.server().cancelTransfer(
            transferID, requestTimeout: .seconds(5), clock: script.clock)

        #expect(canceled.status == nil)
        #expect(canceled.transfer?.phase == .canceled)
        #expect(script.canceled.count == 1 && script.readsAfterCancel >= 3)
    }

    @Test(arguments: ["reading", "writing", "canceled"])
    func aCancelAnsweredWithAStatusReturnsItWithoutReadingTheTransferAgain(phase: String) async throws {
        let script = TransferScript(cancelOverride: { _, script in script.statusReply(phase: phase) })

        let canceled = try await script.server().cancelTransfer(
            transferID, requestTimeout: .seconds(5), clock: script.clock)

        #expect(canceled.transfer == nil)
        let status = try #require(canceled.status)
        #expect(status.id == transferID && status.phase.rawValue == phase && !status.yours && status.holder == .key)
        #expect(script.canceled.count == 1 && script.reads == 0 && script.clock.pauses.isEmpty)
    }

    @Test func aCancelAnsweredWithAStatusIsNotMistakenForARefusalAndIsNotSentAgain() async throws {
        let script = TransferScript(cancelOverride: { cancels, script in
            cancels == 1 ? script.statusReply(phase: "writing") : transferRefusal(503, "unavailable")
        })

        let canceled = try await script.server().cancelTransfer(
            transferID, requestTimeout: .seconds(5), clock: script.clock)

        #expect(canceled.status?.phase == .writing)
        #expect(script.canceled.count == 1)
    }

    @Test func aPreviewCanceledByItsSessionThatTheServerAnswersWithAStatusFailsWithCancelFailedAndTheID() async throws {
        let script = TransferScript(cancelOverride: { _, script in script.statusReply(phase: "previewed") })
        let prepared = try await prepare(script, file: try sheetFile())
        let before = script.reads

        let error = await failure { try await prepared.cancel() }

        let thrown = try #require(error as? TransferFailure, "\(String(describing: error))")
        #expect(thrown.id == transferID && thrown.kind == .request && thrown.code == "cancel_failed")
        #expect(script.canceled.count == 1 && script.reads == before)
    }

    @Test func aTaskCanceledWhoseCancelTheServerAnswersWithAStatusFailsWithCancelFailedAndTheID() async throws {
        let script = TransferScript(
            writingForever: true, cancelOverride: { _, script in script.statusReply(phase: "writing") })

        let result = try await cancelConfirm(script, once: { script.reads >= 3 })

        let thrown = try #require(result.failure as? TransferFailure, "\(result)")
        #expect(thrown.id == transferID && thrown.kind == .request && thrown.code == "cancel_failed")
        #expect(script.canceled.count == 1)
    }

    @Test func aCancelThatIsNeverAnsweredThrowsCancelFailedWithTheIDWithinTheBudget() async throws {
        let script = TransferScript(cancelOverride: { _, _ in transferRefusal(503, "unavailable") })

        let error = await failure {
            try await script.server().cancelTransfer(transferID, requestTimeout: .seconds(5), clock: script.clock)
        }

        let thrown = try #require(error as? TransferFailure, "\(String(describing: error))")
        #expect(thrown.id == transferID && thrown.kind == .request && thrown.code == "cancel_failed")
        #expect(script.clock.now <= .seconds(120) && script.clock.now >= .seconds(119))
    }

    @Test func aTaskCanceledWhenTheCancelGetsNoAnswerThrowsCancelFailedWithTheLastReading() async throws {
        let script = TransferScript(
            reading: 1_000_000, cancelOverride: { _, _ in transferRefusal(503, "unavailable") })

        let result = try await cancelPrepare(script, clock: script.clock)

        let thrown = try #require(result.failure as? TransferFailure, "\(result)")
        #expect(thrown.id == transferID && thrown.code == "cancel_failed" && thrown.kind == .request)
        #expect(thrown.transfer?.phase == .reading)
    }

    @Test func aCancelThatFindsTheTransferCompletedReturnsTheReportWithoutReadingAgain() async throws {
        let script = TransferScript(
            confirmOverride: { _ in .silence }, cancelOverride: { _, script in script.reply(phase: "completed") })
        let reads = Mutex(0)

        let result = try await cancelConfirm(
            script,
            once: {
                reads.withLock { $0 = script.reads }
                return script.confirms.count == 1
            })

        let report = try result.get()
        #expect(report.created == 2)
        #expect(script.canceled.count == 1)
        #expect(script.reads == reads.withLock { $0 })
    }

    @Test func aCancelThatFindsTheTransferFailedThrowsItsFailure() async throws {
        let script = TransferScript(
            confirmOverride: { _ in .silence }, cancelOverride: { _, script in script.reply(phase: "failed") })

        let result = try await cancelConfirm(script, once: { script.confirms.count == 1 })

        let thrown = try #require(result.failure as? TransferFailure, "\(result)")
        #expect(thrown.kind == .failed && thrown.code == "transfer_unreadable")
    }

    @Test func aRefusedConfirmOfAnExpiredPreviewThrowsExpired() async throws {
        let script = TransferScript(
            confirmOverride: { _ in transferRefusal(409, "transfer_not_previewed") },
            override: { reads, script in reads > 1 ? script.reply(phase: "expired") : nil })
        let prepared = try await prepare(script, file: try sheetFile())

        let error = await failure { try await prepared.confirm() }

        let thrown = try #require(error as? TransferFailure)
        #expect(thrown.kind == .expired && thrown.code == "transfer_expired" && thrown.id == transferID)
        #expect(script.confirms.count == 1 && script.reads == 2 && script.canceled.isEmpty)
    }

    @Test func aRefusedConfirmOfACanceledTransferThrowsCanceled() async throws {
        let script = TransferScript(
            confirmOverride: { _ in transferRefusal(409, "transfer_not_previewed") },
            override: { reads, script in reads > 1 ? script.reply(phase: "canceled") : nil })
        let prepared = try await prepare(script, file: try sheetFile())

        let error = await failure { try await prepared.confirm() }

        #expect((error as? TransferFailure)?.kind == .canceled)
        #expect(script.reads == 2)
    }

    @Test func aRefusedConfirmOfATransferAlreadyWritingKeepsFollowingToTheReport() async throws {
        let script = TransferScript(
            confirmOverride: { _ in transferRefusal(409, "transfer_not_previewed") },
            override: { reads, script in
                switch reads {
                case 1: nil
                case 2: script.reply(phase: "writing")
                default: script.reply(phase: "completed")
                }
            })
        let prepared = try await prepare(script, file: try sheetFile())

        let report = try await prepared.confirm()

        #expect(report.created == 2 && script.confirms.count == 1)
    }

    @Test func aRefusedConfirmOfATransferInAPhaseAddedSinceIsFollowed() async throws {
        let script = TransferScript(
            confirmOverride: { _ in transferRefusal(409, "transfer_not_previewed") },
            override: { reads, script in
                switch reads {
                case 1: nil
                case 2: script.reply(phase: "verifying")
                default: script.reply(phase: "completed")
                }
            })
        let prepared = try await prepare(script, file: try sheetFile())

        let report = try await prepared.confirm()

        #expect(report.created == 2 && script.confirms.count == 1)
    }

    @Test func aStartThatIsAnsweredInFlightIsSentAgainUnderTheSameKey() async throws {
        let script = TransferScript(startOverride: { starts in
            switch starts {
            case 1: .failure(.networkConnectionLost)
            case 2: transferRefusal(409, "idempotency_key_in_flight")
            default: nil
            }
        })

        let prepared = try await prepare(script, file: try sheetFile())

        #expect(prepared.id == transferID && script.starts == 3)
        let keys = Set(script.allStarts.compactMap { $0.headers["Idempotency-Key"] })
        #expect(keys.count == 1)
        #expect(script.clock.pauses.count == 2)
    }

    @Test(arguments: [false, true])
    func cancellingTheTaskDuringTheStartReplaysItAndCancelsTheTransfer(inFlightOnce: Bool) async throws {
        let hold = Hold()
        let script = TransferScript(startOverride: { starts in
            switch starts {
            case 1: .held(hold, .silence)
            case 2 where inFlightOnce: transferRefusal(409, "idempotency_key_in_flight")
            default: nil
            }
        })
        let server = try script.server()
        let file = try sheetFile()
        let task = Task {
            try await server.prepareImport(
                file: file, to: .items(type: "note", name: "sheet"), format: nil, options: .init(),
                requestTimeout: .seconds(5), clock: script.clock, onUpdate: nil)
        }
        while script.starts < 1 { try await Task.sleep(for: .milliseconds(10)) }

        task.cancel()
        let result = await task.result

        #expect(throws: CancellationError.self) { try result.get() }
        let starts = script.allStarts
        #expect(starts.count == (inFlightOnce ? 3 : 2))
        #expect(Set(starts.compactMap { $0.headers["Idempotency-Key"] }).count == 1)
        #expect(Set(starts.map(\.body)).count == 1)
        #expect(script.canceled.count == 1)
        hold.release()
    }

    @Test func cancellingTheTaskDuringAnExportReadingLeavesNoFileAndCancelsTheTransfer() async throws {
        let script = TransferScript(kind: "export", reading: 1_000_000)
        let destination = try transferFolder().appendingPathComponent("out.csv")
        let task = Task { try await exporting(script, to: destination, clock: .continuous) }
        while script.reads < 2 { try await Task.sleep(for: .milliseconds(10)) }

        task.cancel()
        let result = await task.result

        #expect(throws: CancellationError.self) { try result.get() }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(script.canceled.count == 1 && script.downloads == 0)
    }

    @Test func aCancelWhoseCallerIsCanceledWhileItIsSentStillFinishesAndReturnsTheEndedReading() async throws {
        let hold = Hold()
        let script = TransferScript(cancelOverride: { cancels, script in
            cancels == 1 ? .held(hold, script.reply(phase: "canceled")) : nil
        })
        let prepared = try await prepare(script, file: try sheetFile())
        let task = Task { try await prepared.cancel() }
        while script.canceled.isEmpty { try await Task.sleep(for: .milliseconds(10)) }

        task.cancel()
        try await Task.sleep(for: .milliseconds(100))
        hold.release()
        let reading = try await task.value

        #expect(reading.phase == .canceled)
        #expect(script.canceled.count == 1)
    }

    @Test func aConfirmFromATaskThatIsAlreadyCanceledSendsNothingAndThrowsCancellation() async throws {
        let script = TransferScript()
        let prepared = try await prepare(script, file: try sheetFile())
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await prepared.confirm()
        }

        let error = await failure { try await task.value }

        #expect(error is CancellationError, "\(String(describing: error))")
        #expect(script.confirms.isEmpty)
        #expect(script.canceled.count == 1)
    }

    @Test func aStartFromATaskCanceledBeforeItIsSentIsNeverRecordedNorSent() async throws {
        let script = TransferScript()
        let session = TransferSession(try script.server(), timeout: .seconds(5), clock: script.clock)
        let progress = TransferProgress()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await session.startNew(.case2(.init(export: .init(format: .csv, _type: "note"))), progress)
        }

        let error = await failure { try await task.value }

        #expect(error is CancellationError, "\(String(describing: error))")
        #expect(progress.start == nil && script.starts == 0)
    }

    @Test func cancellingTheTaskDuringADownloadByIDThrowsCancellation() async throws {
        let script = TransferScript(
            kind: "export", report: exportReport(size: 8), fileOverride: { $0 == 1 ? .silence : nil })
        let destination = try transferFolder().appendingPathComponent("again.csv")
        let server = try script.server()
        let task = Task { try await server.downloadExport(transferID, to: destination, requestTimeout: .seconds(5)) }
        while script.downloads < 1 { try await Task.sleep(for: .milliseconds(10)) }

        task.cancel()
        let error = await failure { try await task.value }

        #expect(error is CancellationError, "\(String(describing: error))")
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func aPollThatNeverSucceedsIsRetriedWithinTheBudgetOnly() async throws {
        let script = TransferScript(override: { _, _ in transferRefusal(503, "unavailable") })

        let error = await failure {
            try await script.server().transfer(transferID, requestTimeout: .seconds(5), clock: script.clock)
        }

        #expect(error is MarfaError)
        let pauses = script.clock.pauses
        #expect(
            pauses.prefix(5) == [
                .milliseconds(100), .milliseconds(200), .milliseconds(400), .milliseconds(800), .milliseconds(1500),
            ])
        #expect(pauses.allSatisfy { $0 <= .milliseconds(1500) })
        #expect(pauses.reduce(.zero, +) <= .seconds(120) && pauses.reduce(.zero, +) >= .seconds(119))
    }

    @Test func aRetryAfterIsWaitedOutOnTheRealClockOnThePublicPath() async throws {
        let read = TransferScript(override: { reads, _ in
            reads == 1 ? transferRefusal(503, "unavailable", ["Retry-After": "1"]) : nil
        })
        let cancel = TransferScript(cancelOverride: { cancels, _ in
            cancels == 1 ? transferRefusal(503, "unavailable", ["Retry-After": "1"]) : nil
        })
        let clock = ContinuousClock()

        let readTime = try await clock.measure { _ = try await read.server().transfer(transferID) }
        let cancelTime = try await clock.measure { _ = try await cancel.server().cancelTransfer(transferID) }

        #expect(readTime >= .seconds(1) && read.reads == 2)
        #expect(cancelTime >= .seconds(1) && cancel.canceled.count == 2)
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

    @Test func anExportSendsOnlyTheFieldsItsSelectionNames() async throws {
        let (relative, device) = ("properties.due_at eq today", TimeZone.current.identifier)
        let selections: [(ItemSelection, [String: String])] = [
            (.filter(#"properties.title eq "Same""#), ["filter": #"properties.title eq "Same""#]),
            (.type("note"), ["type": "note"]),
            (.type("note", filter: "properties.year gt 1900"), ["type": "note", "filter": "properties.year gt 1900"]),
            (.view("shelf"), ["view": "shelf"]),
            (.view("shelf", type: "note"), ["view": "shelf", "type": "note"]),
            (.filter(relative), ["filter": relative, "time_zone": device]),
            (.type("note", filter: relative), ["type": "note", "filter": relative, "time_zone": device]),
            (.view("due"), ["view": "due", "time_zone": device]),
        ]
        for (selection, expected) in selections {
            let data = Data("a,b\n1,2\n".utf8)
            let script = TransferScript(kind: "export", report: exportReport(size: data.count), served: data)
            let destination = try transferFolder().appendingPathComponent("out.csv")

            _ = try await script.server().exportItems(selection, to: destination)

            let sent = try #require(script.scripted.requests(to: "/transfers").first?.json["export"] as? [String: Any])
            let selecting = sent.filter { ["type", "filter", "view", "time_zone"].contains($0.key) }.mapValues {
                "\($0)"
            }
            #expect(selecting == expected, "\(selection)")
        }
    }

    @Test func anExportNamesTheZoneItIsGivenAndReadsNoViewForIt() async throws {
        let script = TransferScript(kind: "export", report: exportReport(size: 8))
        let destination = try transferFolder().appendingPathComponent("out.csv")

        _ = try await script.server().exportItems(
            .view("due"), to: destination, options: ExportOptions(timeZone: TimeZone(identifier: "Asia/Tokyo")))

        let sent = try #require(script.scripted.requests(to: "/transfers").first?.json["export"] as? [String: Any])
        #expect(sent["time_zone"] as? String == "Asia/Tokyo")
        #expect(script.scripted.requests(to: "/items/due").isEmpty)
    }

    @Test func anExportOfAViewThatCannotBeReadIsNotStarted() async throws {
        let script = TransferScript(kind: "export", report: exportReport(size: 8))
        let destination = try transferFolder().appendingPathComponent("out.csv")

        let error = await failure { try await script.server().exportItems(.view("gone"), to: destination) }

        guard case .notFound? = error as? MarfaError else {
            Issue.record("expected notFound, got \(String(describing: error))")
            return
        }
        #expect(script.starts == 0)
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
        #expect(script.clock.pauses == [.milliseconds(100)])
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
        let script = TransferScript(
            kind: "export", report: exportReport(size: 8), fileOverride: { $0 == 1 ? .silence : nil })
        let destination = try transferFolder().appendingPathComponent("out.csv")
        let task = Task { try await exporting(script, to: destination, clock: .continuous) }
        while script.downloads < 1 { try await Task.sleep(for: .milliseconds(10)) }

        task.cancel()
        let error = await failure { try await task.value }

        let thrown = try #require(error as? TransferFailure, "\(String(describing: error))")
        #expect(thrown.id == transferID && thrown.kind == .request && thrown.code == "download_canceled")
        #expect(thrown.transfer?.phase == .completed && thrown.transfer?.report?.value2?.records == 2)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(script.canceled.isEmpty)

        let again = try await script.server().downloadExport(transferID, to: destination, requestTimeout: .seconds(5))
        #expect(again.records == 2)
        #expect(FileManager.default.fileExists(atPath: destination.path))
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

    @Test func aPhaseAddedSinceIsFollowedUntilTheTransferFinishes() async throws {
        let script = TransferScript(
            kind: "export",
            override: { read, script in
                guard read == 3 else { return script.reply(phase: "resting") }
                let ended = script.body(phase: "failed")
                return answered(200, ended.replacing(#""phase":"failed""#, with: #""phase":"superseded""#))
            })
        let destination = try transferFolder().appendingPathComponent("out.csv")

        let error = await failure { try await exporting(script, to: destination) }

        let thrown = try #require(error as? TransferFailure, "\(String(describing: error))")
        #expect(thrown.kind == .unexpected && thrown.transfer?.phase == .other("superseded"))
        #expect(script.reads == 3)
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
        #expect(canceled.transfer?.phase == .canceled)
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
