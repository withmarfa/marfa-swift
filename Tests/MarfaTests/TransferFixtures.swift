import Foundation
import MarfaTesting
import MarfaTypes
import Synchronization

@testable import Marfa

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

final class Pauses: Sendable {
    private let held = Mutex<[Duration]>([])

    var all: [Duration] { held.withLock { $0 } }
    func record(_ pause: Duration) { held.withLock { $0.append(pause) } }
}

func transferServer(_ scripted: ScriptedAuthServer) throws -> Server {
    let credential = try Credential.keeping(
        accessToken: "at-1", refreshToken: nil, scopes: ["core.note:read"], server: scripted.url,
        keychain: MemoryKeychain().keychain, service: "com.withmarfa.marfa-swift.tests",
        session: scripted.transport().session)
    return try Server(url: scripted.url, credential: credential)
}

func transferFolder() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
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

func exportReport(size: Int) -> String {
    """
    {"complete":true,"stopped":null,"format":"csv","records":2,"size_bytes":\(size),"file_name":"export.csv",\
    "type":null,"left_out":{},"in_bin":0,"formula_cells":0,"guarded_cells":0,"undeclared_records":0,\
    "undeclared_names":[],"withheld_records":0}
    """
}

// A server that holds one transfer. It answers `reading` while the file is read for the first `reading` polls, and
// then `previewed`; once confirmed it answers `writing` once and then `ending`.
final class TransferScript: Sendable {
    struct State {
        var reads = 0
        var confirmed = false
        var starts = 0
        var confirms = 0
        var downloads = 0
    }

    let scripted = ScriptedAuthServer()
    let pauses = Pauses()
    private let state = Mutex(State())
    private let kind: String
    private let reading: Int
    private let ending: String
    private let report: String
    private let served: Data
    // Answers the nth read of the transfer instead of the script, when it returns a reply.
    private let override: @Sendable (Int) -> ScriptedAuthServer.Reply?
    // Answer the nth confirm and the nth download of the file in the same way.
    private let confirmOverride: @Sendable (Int) -> ScriptedAuthServer.Reply?
    private let fileOverride: @Sendable (Int) -> ScriptedAuthServer.Reply?
    private let cancelReply: ScriptedAuthServer.Reply?

    init(
        kind: String = "import", reading: Int = 0, ending: String = "completed", report: String = emptyReport,
        served: Data = Data("a,b\n1,2\n".utf8),
        cancelReply: ScriptedAuthServer.Reply? = nil,
        confirmOverride: @escaping @Sendable (Int) -> ScriptedAuthServer.Reply? = { _ in nil },
        fileOverride: @escaping @Sendable (Int) -> ScriptedAuthServer.Reply? = { _ in nil },
        override: @escaping @Sendable (Int) -> ScriptedAuthServer.Reply? = { _ in nil }
    ) {
        self.cancelReply = cancelReply
        self.confirmOverride = confirmOverride
        self.fileOverride = fileOverride
        self.kind = kind
        self.reading = reading
        self.ending = ending
        self.report = report
        self.served = served
        self.override = override
        scripted.answer { [unowned self] in self.answer($0) }
    }

    var reads: Int { state.withLock { $0.reads } }
    var starts: Int { state.withLock { $0.starts } }
    var downloads: Int { state.withLock { $0.downloads } }
    var canceled: [ScriptedAuthServer.Request] { scripted.requests(to: "/transfers/\(transferID)/cancel") }
    var confirms: [ScriptedAuthServer.Request] { scripted.requests(to: "/transfers/\(transferID)/confirm") }

    func server() throws -> Server { try transferServer(scripted) }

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
        case "canceled": fields += #","finished_at":"2026-12-08T10:00:01.000Z""#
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
            state.withLock { $0.starts += 1 }
            return answered(202, body(phase: "queued"))
        case ("GET", transfer):
            let (reads, confirmed) = state.withLock { state -> (Int, Bool) in
                state.reads += 1
                return (state.reads, state.confirmed)
            }
            if let reply = override(reads) { return reply }
            if kind == "export" { return answered(200, body(phase: reads <= reading ? "reading" : ending)) }
            if !confirmed { return answered(200, body(phase: reads <= reading ? "reading" : "previewed")) }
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
            return cancelReply ?? answered(200, body(phase: "canceled"))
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
