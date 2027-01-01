import Foundation
import MarfaTestSupport
import MarfaTesting
import MarfaTypes
import Synchronization

@testable import Marfa
@testable import MarfaAPI

let transferContract = ["X-Marfa-Contract": String(marfaContractVersion)]
let transferID = "01900000-0000-7000-8000-0000000000aa"

func answered(_ status: Int, _ text: String, _ headers: [String: String] = [:]) -> ScriptedAuthServer.Reply {
    .raw(
        status, Data(text.utf8),
        headers: transferContract.merging(["Content-Type": "application/json"]) { $1 }.merging(headers) { $1 })
}

func transferRefusal(_ status: Int, _ code: String, _ headers: [String: String] = [:]) -> ScriptedAuthServer.Reply {
    answered(status, #"{"error":{"code":"\#(code)","message":"scripted \#(code)"}}"#, headers)
}

// Returns from every pause at once, advancing its own time by the pause, so a budget of minutes runs in no time. With
// `stall`, a pause lasts a minute of real time instead, which only a canceled task cuts short.
final class StepClock: TransferClock {
    private let state = Mutex<(now: Duration, pauses: [Duration])>((.zero, []))
    private let stall: Bool

    init(stall: Bool = false) { self.stall = stall }

    var now: Duration { state.withLock { $0.now } }
    var pauses: [Duration] { state.withLock { $0.pauses } }

    func sleep(for pause: Duration) async throws {
        try Task.checkCancellation()
        state.withLock {
            $0.now += pause
            $0.pauses.append(pause)
        }
        if stall { try await Task.sleep(for: .seconds(60)) }
    }
}

func transferServer(_ scripted: ScriptedAuthServer) throws -> Server {
    let credential = try Credential.keeping(
        accessToken: "at-1", refreshToken: nil, scopes: ["core.note:read"], server: scripted.url,
        keychain: MemoryKeychain().keychain, service: "com.withmarfa.marfa-swift.tests",
        session: scripted.transport().session)
    return try Server(url: scripted.url, credential: credential)
}

func transferFolder() throws -> URL {
    let directory = TestRun.folder.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

func transferFile(_ name: String, _ text: String) throws -> URL {
    let url = try transferFolder().appendingPathComponent(name)
    try Data(text.utf8).write(to: url)
    return url
}

let emptyReport = """
    {"saved":true,"complete":true,"created":2,"updated":0,"unchanged":0,"refused":[],"changed_since_preview":[],\
    "failed":[],"unsettled":[],"links_not_written":[],"not_attempted":0,"stopped":null,"table":null,"table_maybe":null,\
    "undo":{"row_batches":[],"created_items":[],"changed_items":[],"added_links":[],"moved_links":[],"removed_links":[]},\
    "totals":{"refused":0,"changed_since_preview":0,"failed":0,"unsettled":0,"links_not_written":0}}
    """

let canceledImportReport =
    emptyReport
    .replacingOccurrences(of: #""created":2"#, with: #""created":3"#)
    .replacingOccurrences(of: #""complete":true"#, with: #""complete":false"#)
    .replacingOccurrences(of: #""stopped":null"#, with: #""stopped":"Canceled while writing.""#)
    .replacingOccurrences(of: #""created_items":[]"#, with: #""created_items":["item-1","item-2","item-3"]"#)

func exportReport(size: Int) -> String {
    """
    {"complete":true,"stopped":null,"format":"csv","records":2,"size_bytes":\(size),"file_name":"export.csv",\
    "type":null,"left_out":{},"in_bin":0,"formula_cells":0,"guarded_cells":0,"undeclared_records":0,\
    "undeclared_names":[],"withheld_records":0}
    """
}

// A server that holds one transfer. It answers `reading` while the file is read for the first `reading` polls, and
// then `previewed`; once confirmed it answers `writing` once and then `ending`, or `writing` for as long as
// `writingForever`. A cancel is answered `canceled`, and reads show it so after `cancelEnds` more reads; until then both
// show the phase the transfer was in.
final class TransferScript: Sendable {
    struct State {
        var reads = 0
        var confirmed = false
        var starts = 0
        var confirms = 0
        var downloads = 0
        var cancels = 0
        var canceled = false
        var readsAtCancel = 0
        var untilCanceled = 0
    }

    let scripted = ScriptedAuthServer()
    let clock = StepClock()
    private let state = Mutex(State())
    private let kind: String
    private let reading: Int
    private let ending: String
    private let report: String
    private let served: Data
    private let writingForever: Bool
    private let cancelEnds: Int
    private let canceledReport: String
    // Answers the nth read of the transfer instead of the script, when it returns a reply.
    private let override: @Sendable (Int, TransferScript) -> ScriptedAuthServer.Reply?
    // Answer the nth start, confirm, cancel and download of the file in the same way.
    private let startOverride: @Sendable (Int) -> ScriptedAuthServer.Reply?
    private let confirmOverride: @Sendable (Int) -> ScriptedAuthServer.Reply?
    private let cancelOverride: @Sendable (Int, TransferScript) -> ScriptedAuthServer.Reply?
    private let fileOverride: @Sendable (Int) -> ScriptedAuthServer.Reply?

    init(
        kind: String = "import", reading: Int = 0, ending: String = "completed", report: String = emptyReport,
        served: Data = Data("a,b\n1,2\n".utf8), writingForever: Bool = false, cancelEnds: Int = 0,
        canceledReport: String = canceledImportReport,
        startOverride: @escaping @Sendable (Int) -> ScriptedAuthServer.Reply? = { _ in nil },
        confirmOverride: @escaping @Sendable (Int) -> ScriptedAuthServer.Reply? = { _ in nil },
        cancelOverride: @escaping @Sendable (Int, TransferScript) -> ScriptedAuthServer.Reply? = { _, _ in nil },
        fileOverride: @escaping @Sendable (Int) -> ScriptedAuthServer.Reply? = { _ in nil },
        override: @escaping @Sendable (Int, TransferScript) -> ScriptedAuthServer.Reply? = { _, _ in nil }
    ) {
        self.writingForever = writingForever
        self.cancelEnds = cancelEnds
        self.canceledReport = canceledReport
        self.startOverride = startOverride
        self.cancelOverride = cancelOverride
        self.confirmOverride = confirmOverride
        self.fileOverride = fileOverride
        self.kind = kind
        self.reading = reading
        self.ending = ending
        self.report = report
        self.served = served
        self.override = override
        // A request canceled as its test ends can still arrive after the script is gone.
        scripted.answer { [weak self] in self?.answer($0) ?? .silence }
    }

    var reads: Int { state.withLock { $0.reads } }
    var starts: Int { state.withLock { $0.starts } }
    var downloads: Int { state.withLock { $0.downloads } }
    var readsAfterCancel: Int { state.withLock { $0.reads - $0.readsAtCancel } }
    var allStarts: [ScriptedAuthServer.Request] { scripted.requests(to: "/transfers") }

    func reply(phase: String) -> ScriptedAuthServer.Reply { answered(200, body(phase: phase)) }
    var canceled: [ScriptedAuthServer.Request] { scripted.requests(to: "/transfers/\(transferID)/cancel") }
    var confirms: [ScriptedAuthServer.Request] { scripted.requests(to: "/transfers/\(transferID)/confirm") }

    func server() throws -> Server { try transferServer(scripted) }

    // What a credential with `instance.maintain` that did not start the transfer is answered.
    func statusReply(phase: String, yours: Bool = false) -> ScriptedAuthServer.Reply {
        answered(
            200,
            """
            {"id":"\(transferID)","kind":"\(kind)","phase":"\(phase)","holder":"key","yours":\(yours),\
            "created_at":"2026-12-08T10:00:00.000Z","updated_at":"2026-12-08T10:00:00.000Z","progress":{"records":2,\
            "sent":0,"created":0,"updated":0,"unchanged":0,"refused":0,"failed":0}}
            """)
    }

    func body(phase: String) -> String {
        let preview = """
            {"counts":{"new":2,"changed":0,"unchanged":0,"refused":0},"columns":[{"header":"a","to":"a"}],\
            "new_table":null,"column_hints":[],"samples":[],"records":[],"records_total":0,"records_listed":true}
            """
        var fields = """
            "id":"\(transferID)","kind":"\(kind)","phase":"\(phase)","created_at":"2026-12-08T10:00:00.000Z",\
            "updated_at":"2026-12-08T10:00:00.000Z","progress":{"records":2,"sent":0,"created":0,"updated":0,\
            "unchanged":0,"refused":0,"failed":0}
            """
        if kind == "import" {
            fields += #","confirm":false,"target":{"kind":"items","type":"note","name":"sheet"}"#
            if phase == "previewed" || phase == "writing" || phase == "completed" {
                fields += #","preview":\#(preview)"#
            }
        } else {
            fields += #","export":{"format":"csv","type":"note"}"#
        }
        switch phase {
        case "completed": fields += #","finished_at":"2026-12-08T10:00:01.000Z","report":\#(report)"#
        case "failed":
            fields +=
                #","finished_at":"2026-12-08T10:00:01.000Z","error":{"code":"transfer_unreadable","message":"The file could not be read."}"#
        case "expired":
            fields +=
                #","finished_at":"2026-12-08T11:00:00.000Z","error":{"code":"transfer_expired","message":"Nobody confirmed the preview."}"#
        case "canceled":
            let shown = kind == "import" ? #","report":\#(canceledReport)"# : ""
            fields += #","finished_at":"2026-12-08T10:00:01.000Z"\#(shown)"#
        default: break
        }
        return "{\(fields)}"
    }

    private func answer(_ request: ScriptedAuthServer.Request) -> ScriptedAuthServer.Reply {
        let transfer = "/transfers/\(transferID)"
        switch (request.method, request.path) {
        case ("POST", "/blobs"):
            return answered(201, #"{"hash":"sha256-abc","mime_type":"text/csv","size_bytes":\#(request.body.count)}"#)
        case ("POST", "/transfers"):
            let starts = state.withLock { state -> Int in
                state.starts += 1
                return state.starts
            }
            return startOverride(starts) ?? answered(202, body(phase: "queued"))
        case ("GET", "/items/shelf"):
            return answered(200, #"{"item":{"id":"shelf","properties":{"title":"Shelf"}}}"#)
        case ("GET", "/items/due"):
            return answered(
                200, #"{"item":{"id":"due","properties":{"query":{"filter":"properties.due_at eq today"}}}}"#)
        case ("GET", transfer):
            let (reads, confirmed, afterCancel) = state.withLock { state -> (Int, Bool, String?) in
                state.reads += 1
                guard state.canceled else { return (state.reads, state.confirmed, nil) }
                state.untilCanceled -= 1
                let shown = state.untilCanceled < 0 ? "canceled" : (state.confirmed ? "writing" : "reading")
                return (state.reads, state.confirmed, shown)
            }
            if let reply = override(reads, self) { return reply }
            if let afterCancel { return answered(200, body(phase: afterCancel)) }
            if kind == "export" { return answered(200, body(phase: reads <= reading ? "reading" : ending)) }
            if !confirmed { return answered(200, body(phase: reads <= reading ? "reading" : "previewed")) }
            if writingForever { return answered(200, body(phase: "writing")) }
            return answered(200, body(phase: state.withLock { $0.reads } > reading + 1 ? ending : "writing"))
        case ("POST", "\(transfer)/confirm"):
            let confirms = state.withLock { state -> Int in
                state.confirms += 1
                return state.confirms
            }
            if let reply = confirmOverride(confirms) { return reply }
            state.withLock {
                $0.confirmed = true
                $0.reads = reading
            }
            return answered(202, body(phase: "writing"))
        case ("POST", "\(transfer)/cancel"):
            let cancels = state.withLock { state -> Int in
                state.cancels += 1
                return state.cancels
            }
            if let reply = cancelOverride(cancels, self) { return reply }
            let open = state.withLock { state -> String in
                state.canceled = true
                state.readsAtCancel = state.reads
                state.untilCanceled = cancelEnds
                return state.confirmed ? "writing" : "reading"
            }
            return answered(200, body(phase: cancelEnds > 0 ? open : "canceled"))
        case ("GET", "\(transfer)/file"):
            let downloads = state.withLock { state -> Int in
                state.downloads += 1
                return state.downloads
            }
            if let reply = fileOverride(downloads) { return reply }
            return .raw(200, served, headers: transferContract.merging(["Content-Type": "text/csv"]) { $1 })
        default:
            return transferRefusal(404, "not_found")
        }
    }
}

extension TransferCancellation {
    var transfer: Components.Schemas.Transfer? {
        if case .transfer(let transfer) = self { transfer } else { nil }
    }

    var status: Components.Schemas.TransferStatus? {
        if case .status(let status) = self { status } else { nil }
    }
}

extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { error } else { nil }
    }
}
