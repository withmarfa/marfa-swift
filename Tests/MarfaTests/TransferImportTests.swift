import Foundation
import MarfaTypes
import Testing

@testable import Marfa

@Suite(.timeLimit(.minutes(2)))
struct TransferImportTests {
    private static let table = ImportTarget.rows(item: Cellar.item, table: "wines")

    @Test func previewsACSVImportAndSavesItOnlyOnConfirmation() async throws {
        let cellar = Cellar()
        let server = try cellar.server()
        let url = try transferFile(
            "wines.csv", "Name,Vintage,Note\n\"Rioja, Reserva\",2019,\"two\nlines\"\nFino,2020,\n")
        let file = try await ImportFile(contentsOf: url)
        #expect(file.format == .csv)
        #expect(file.summary.headers == ["Name", "Vintage", "Note"])
        #expect(file.summary.records == 2)

        let prepared = try await server.prepareImport(
            file, to: Self.table, options: ImportOptions(matchKey: "Name"))
        #expect(prepared.preview.counts == PreviewCounts(new: 2, changed: 0, unchanged: 0, refused: 0))
        #expect(prepared.preview.records.first?.key == "Rioja, Reserva")
        #expect(prepared.preview.samples.count == 2)
        #expect(prepared.routing.map(\.to) == ["name", "vintage", "note"])
        #expect(cellar.writes.isEmpty, "a preview writes nothing")

        let report = try await prepared.confirm()
        #expect(report.complete)
        #expect(report.created == 2)
        #expect(report.cause == nil)
        #expect(report.undo.rowBatches == ["b1"])
        #expect(cellar.stored.count == 2)
        #expect(cellar.stored.first?.values.contains(#""note":"two\nlines""#) == true)

        let write = try #require(cellar.writes.first)
        #expect(write.headers["Authorization"] == "Bearer at-1")
        #expect(write.headers["X-Marfa-Contract"] == String(marfaContractVersion))
        #expect(write.headers["Idempotency-Key"]?.isEmpty == false)
        #expect(cellar.writes.count == 1)
    }

    @Test func confirmsAnImportOnce() async throws {
        let cellar = Cellar()
        let prepared = try await Self.prepared(cellar, wines(2))
        _ = try await prepared.confirm()
        await #expect {
            try await prepared.confirm()
        } throws: { error in
            guard case .invalid = error as? MarfaError else { return false }
            return true
        }
        #expect(cellar.writes.count == 1)
    }

    @Test func refusesARecordTheFileGetsWrongAndWritesTheRest() async throws {
        let cellar = Cellar()
        let prepared = try await Self.prepared(cellar, "Name,Vintage\nRioja,2019\nFino,not a year\nCava,2021\n")
        #expect(prepared.preview.counts == PreviewCounts(new: 2, changed: 0, unchanged: 0, refused: 1))
        let refused = try #require(
            prepared.preview.records.first { if case .refused = $0.outcome { true } else { false } })
        #expect(refused.place == .line(3))

        let report = try await prepared.confirm()
        #expect(report.created == 2)
        #expect(report.refused.count == 1)
        #expect(!report.complete)
        #expect(cellar.stored.map(\.id).count == 2)
    }

    @Test func leavesTheRowsOfABatchUnsettledWhenItsAnswersKeepFailing() async throws {
        let cellar = Cellar { count in count >= 2 ? .failure(.networkConnectionLost) : nil }
        let prepared = try await Self.prepared(cellar, wines(2500))
        let report = try await prepared.confirm()

        #expect(report.created == 1000)
        #expect(report.undo.rowBatches == ["b1"])
        #expect(report.unsettled.count == 1000)
        #expect(report.notAttempted == 500)
        #expect(report.stopped != nil)
        #expect(!report.complete)
        let unsettled = UInt64(report.unsettled.count)
        let failed = UInt64(report.failed.count)
        let total: UInt64 = report.created + unsettled + report.notAttempted + failed
        #expect(total == 2500)
    }

    @Test func endsTheImportWhenTheServerForbidsTheWrite() async throws {
        let cellar = Cellar { count in
            count == 2 ? jsonReply(403, #"{"error":{"code":"forbidden","message":"The key may not write."}}"#) : nil
        }
        let prepared = try await Self.prepared(cellar, wines(2500))
        let report = try await prepared.confirm()

        #expect(report.created == 1000)
        #expect(report.failed.count == 1000)
        #expect(report.notAttempted == 500)
        #expect(report.unsettled.isEmpty)
        guard case .forbidden = report.cause else {
            Issue.record("the cause was \(String(describing: report.cause))")
            return
        }
        #expect(cellar.writes.count == 2, "nothing is sent after the refusal")
    }

    @Test func endsTheImportWhenTheSignInCannotBeRenewed() async throws {
        let cellar = Cellar { count in
            count == 2 ? jsonReply(401, #"{"error":{"code":"unauthorized","message":"The token expired."}}"#) : nil
        }
        let prepared = try await Self.prepared(cellar, wines(2500))
        let report = try await prepared.confirm()

        #expect(report.created == 1000)
        #expect(report.failed.isEmpty)
        #expect(report.unsettled.isEmpty)
        #expect(report.notAttempted == 1500)
        guard case .signedOut = report.cause else {
            Issue.record("the cause was \(String(describing: report.cause))")
            return
        }
        #expect(cellar.writes.count == 2, "nothing is sent after the refusal")
    }

    @Test func waitsForTheSecondsANamedRateLimitAsksFor() async throws {
        let asked = Pauses()
        let witness = Pauses()
        let limit = #"{"error":{"code":"rate_limited","message":"Slow down."}}"#
        let withHeader = Cellar { count in count == 1 ? answered(429, limit, ["Retry-After": "3"]) : nil }
        let without = Cellar { count in count == 1 ? answered(429, limit) : nil }

        let report = try await Self.prepared(withHeader, wines(2), pauses: asked).confirm()
        let witnessed = try await Self.prepared(without, wines(2), pauses: witness).confirm()

        #expect(asked.all == [.seconds(3)])
        #expect(witness.all == [.seconds(1)], "without the header the machine waits its own first step")
        #expect(report.created == 2)
        #expect(witnessed.created == 2)
        #expect(withHeader.writes.count == 2)
    }

    @Test func waitsUntilTheDateAnUnnamedAnswerNamesAgainstItsOwnDateHeader() async throws {
        let pauses = Pauses()
        let cellar = Cellar { count in
            count == 1
                ? .raw(
                    503, Data(),
                    headers: [
                        "Retry-After": "Sun, 06 Nov 1994 08:49:42 GMT", "Date": "Sun, 06 Nov 1994 08:49:37 GMT",
                    ])
                : nil
        }
        let report = try await Self.prepared(cellar, wines(2), pauses: pauses).confirm()

        #expect(pauses.all == [.seconds(5)])
        #expect(report.created == 2)
        #expect(report.unsettled.isEmpty)
    }

    @Test func recordsAWriteTheServerDeclinedOnTheContractAsFailedNotUnsettled() async throws {
        let cellar = Cellar { count in
            count == 2
                ? answered(
                    412, #"{"error":{"code":"contract_mismatch","message":"Another contract."}}"#,
                    ["X-Error-Code": "contract_mismatch"])
                : nil
        }
        let report = try await Self.prepared(cellar, wines(2500)).confirm()

        #expect(report.created == 1000)
        #expect(report.failed.count == 1000)
        #expect(report.notAttempted == 500)
        #expect(report.unsettled.isEmpty)
        #expect(cellar.writes.count == 2, "nothing is sent after the refusal")
    }

    @Test func endsTheImportWhenTheKeyMayNotWriteBecauseItIsNotAnAppSignIn() async throws {
        let cellar = Cellar { count in
            count == 2
                ? jsonReply(403, #"{"error":{"code":"app_sign_in_required","message":"Sign in from an app."}}"#) : nil
        }
        let report = try await Self.prepared(cellar, wines(2500)).confirm()

        #expect(report.created == 1000)
        #expect(report.failed.count == 1000)
        #expect(report.notAttempted == 500)
        #expect(report.unsettled.isEmpty)
        guard case .appSignInRequired = report.cause else {
            Issue.record("the cause was \(String(describing: report.cause))")
            return
        }
        #expect(cellar.writes.count == 2, "nothing is sent after the refusal")
    }

    @Test(arguments: [true, false])
    func leavesAWriteUnsettledWhenItIsAnsweredWithARedirect(named: Bool) async throws {
        let cellar = Cellar { count in
            guard count == 2 else { return nil }
            let headers = ["Location": "https://elsewhere.example/"]
            return .raw(302, Data(), headers: named ? transferContract.merging(headers) { $1 } : headers)
        }
        let report = try await Self.prepared(cellar, wines(2500)).confirm()

        #expect(report.created == 1000)
        #expect(report.unsettled.count == 1000)
        #expect(report.failed.isEmpty)
        guard case .redirected = report.cause else {
            Issue.record("the cause was \(String(describing: report.cause))")
            return
        }
    }

    @Test(arguments: [
        (
            MarfaError.contractMismatch(
                served: nil, expected: 1, status: 412, writeSent: false, message: "m", server: nil), "notSent"
        ),
        (
            .contractMismatch(served: nil, expected: 1, status: 200, writeSent: true, message: "m", server: nil),
            "failed"
        ),
        (.appSignInRequired(message: "m", server: nil), "refused 403"),
        (.renewalRefused(reason: .refused, message: "m"), "notSent"),
        (.signedOut(origin: "o", message: "m"), "notSent"),
        (.redirected(origin: "o", status: 302, location: nil, message: "m", server: nil), "failed"),
        (.network(message: "m"), "lost"),
        (.canceled(message: "m"), "canceledInFlight"),
    ])
    func classifiesWhatTheServerDidWithAWriteByTheErrorItFailedWith(error: MarfaError, expected: String) {
        #expect(Self.label(ImportDriver.outcome(for: error)) == expected)
    }

    private static func label(_ outcome: ImportDriver.Outcome) -> String {
        switch outcome {
        case .answered(.lost): "lost"
        case .answered: "answered"
        case .refused(.reply(let status, _, _), _): "refused \(status)"
        case .refused: "refused"
        case .failed: "failed"
        case .notSent: "notSent"
        case .canceledInFlight: "canceledInFlight"
        }
    }

    @Test func reportsAWriteInFlightAsUnsettledWhenTheTaskIsCanceled() async throws {
        let cellar = Cellar { count in count == 1 ? .silence : nil }
        let prepared = try await Self.prepared(cellar, wines(1500))
        let task = Task { try await prepared.confirm() }
        while cellar.writes.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        let report = try await task.value

        #expect(report.created == 0)
        #expect(report.unsettled.count == 1000)
        #expect(report.notAttempted == 500)
        guard case .canceled = report.cause else {
            Issue.record("the cause was \(String(describing: report.cause))")
            return
        }
        #expect(cellar.writes.count == 1)
    }

    @Test func reportsEveryRecordNotAttemptedWhenTheTaskIsCanceledBeforeTheFirstWrite() async throws {
        let cellar = Cellar()
        let prepared = try await Self.prepared(cellar, wines(3))
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await prepared.confirm()
        }
        task.cancel()
        let report = try await task.value

        #expect(report.notAttempted == 3)
        #expect(report.unsettled.isEmpty)
        #expect(report.created == 0)
        guard case .canceled = report.cause else {
            Issue.record("the cause was \(String(describing: report.cause))")
            return
        }
        #expect(cellar.writes.isEmpty)
    }

    @Test func throwsCanceledFromAPreviewAndSavesNothing() async throws {
        let cellar = Cellar()
        let server = try cellar.server()
        let file = try await ImportFile(contentsOf: try transferFile("wines.csv", wines(3)))
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await server.prepareImport(file, to: Self.table, options: ImportOptions(matchKey: "Name"))
        }
        task.cancel()
        await #expect {
            _ = try await task.value
        } throws: { error in
            guard case .canceled = error as? MarfaError else { return false }
            return true
        }
        #expect(cellar.writes.isEmpty)
    }

    @Test func importsItemsOfATypeUnderANamedSource() async throws {
        let scripted = ScriptedAuthServer { request in
            switch (request.method, request.path) {
            case ("GET", "/types/user.note"):
                return jsonReply(
                    #"{"id":"user.note","fields":{"title":{"type":"string","label":"Title","required":true}}}"#)
            case ("GET", "/items"): return jsonReply(#"{"data":[],"next_cursor":null}"#)
            case ("POST", "/items/bulk"):
                let items = request.json["items"] as? [[String: Any]] ?? []
                let results = items.enumerated().map { index, item in
                    #"{"index":\#(index),"outcome":"created","id":"\#(item["id"] as? String ?? "")"}"#
                }
                return jsonReply(#"{"results":[\#(results.joined(separator: ","))]}"#)
            default: return jsonReply(404, #"{"error":{"code":"not_found","message":"no such route"}}"#)
            }
        }
        let server = try transferServer(scripted)
        let file = try await ImportFile(contentsOf: try transferFile("notes.csv", "ref,title\nn1,One\nn2,Two\n"))
        let prepared = try await server.prepareImport(
            file, to: .items(type: "user.note"), options: ImportOptions(name: "notes", matchKey: "ref"))
        #expect(prepared.preview.counts.new == 2)
        #expect(scripted.requests.filter { $0.method == "POST" }.isEmpty)

        let report = try await prepared.confirm()
        #expect(report.created == 2)
        #expect(report.undo.createdItems.count == 2)
        let write = try #require(scripted.requests(to: "/items/bulk").first)
        let items = try #require(write.json["items"] as? [[String: Any]])
        #expect(items.allSatisfy { $0["source"] as? String == "import:user.note/notes" })
    }

    @Test(arguments: [
        ImportTarget.rows(item: "a/b", table: "wines"), ImportTarget.rows(item: "..", table: "wines"),
        ImportTarget.rows(item: Cellar.item, table: "wines?x=1"), ImportTarget.rows(item: Cellar.item, table: ""),
        ImportTarget.items(type: "user.note/../x"),
    ])
    func refusesATargetNameThatIsNotOneSegmentWithoutAskingTheServer(target: ImportTarget) async throws {
        let cellar = Cellar()
        let file = try await ImportFile(contentsOf: try transferFile("wines.csv", wines(1)))
        await #expect {
            _ = try await cellar.server().prepareImport(file, to: target)
        } throws: { error in
            guard case .invalid = error as? MarfaError else { return false }
            return true
        }
        #expect(cellar.scripted.requests.isEmpty)
    }

    @Test func refusesATableTheItemDoesNotHold() async throws {
        let cellar = Cellar()
        let file = try await ImportFile(contentsOf: try transferFile("wines.csv", wines(1)))
        await #expect {
            _ = try await cellar.server().prepareImport(file, to: .rows(item: Cellar.item, table: "beers"))
        } throws: { error in
            guard case .invalid(let message) = error as? MarfaError else { return false }
            return message.contains("wines")
        }
    }

    @Test func refusesAFileThatCannotBeReadAsATransfer() async throws {
        await #expect {
            _ = try await ImportFile(contentsOf: try transferFile("wines.docx", "x"))
        } throws: { error in
            guard case .invalid = error as? MarfaError else { return false }
            return true
        }
        await #expect {
            _ = try await ImportFile(contentsOf: URL(filePath: "/nonexistent/wines.csv"))
        } throws: { error in
            guard case .io = error as? MarfaError else { return false }
            return true
        }
        await #expect(throws: MarfaError.self) {
            _ = try await ImportFile(contentsOf: try transferFile("empty.csv", ""))
        }
        await #expect(throws: MarfaError.self) {
            _ = try await ImportFile(contentsOf: try transferFile("twice.csv", "Name,Name\na,b\n"))
        }
    }

    @Test func readsAFileInAFormatItsExtensionDoesNotName() async throws {
        let file = try await ImportFile(
            contentsOf: try transferFile("wines.txt", "Name\tVintage\nRioja\t2019\n"), format: .tsv)
        #expect(file.format == .tsv)
        #expect(file.summary.headers == ["Name", "Vintage"])
    }

    private static func prepared(_ cellar: Cellar, _ text: String, pauses: Pauses = Pauses()) async throws
        -> PreparedImport
    {
        let file = try await ImportFile(contentsOf: try transferFile("wines.csv", text))
        return try await cellar.server().prepareImport(
            file, to: Self.table, options: ImportOptions(), requestTimeout: Server.defaultTimeout,
            pause: { pauses.record($0) })
    }
}
