import Foundation
import MarfaTesting
import MarfaTypes
import Synchronization

@testable import Marfa

let transferContract = ["X-Marfa-Contract": String(marfaContractVersion)]

func jsonReply(_ status: Int = 200, _ text: String) -> ScriptedAuthServer.Reply {
    .raw(status, Data(text.utf8), headers: transferContract.merging(["Content-Type": "application/json"]) { $1 })
}

func jsonReply(_ text: String) -> ScriptedAuthServer.Reply { jsonReply(200, text) }

func answered(_ status: Int, _ text: String, _ headers: [String: String] = [:]) -> ScriptedAuthServer.Reply {
    .raw(
        status, Data(text.utf8),
        headers: transferContract.merging(["Content-Type": "application/json"]) { $1 }.merging(headers) { $1 })
}

final class Pauses: Sendable {
    private let held = Mutex<[Duration]>([])

    var all: [Duration] { held.withLock { $0 } }
    func record(_ pause: Duration) { held.withLock { $0.append(pause) } }
}

func transferServer(_ scripted: ScriptedAuthServer, refreshToken: String? = nil) throws -> Server {
    let credential = try Credential.keeping(
        accessToken: "at-1", refreshToken: refreshToken, scopes: ["core.note:read"], server: scripted.url,
        keychain: MemoryKeychain().keychain, service: "com.withmarfa.marfa-swift.tests",
        session: scripted.transport().session)
    return try Server(url: scripted.url, credential: credential)
}

func transferFile(_ name: String, _ text: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(name)
    try Data(text.utf8).write(to: url)
    return url
}

func transferFolder() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

// The parts of Marfa's API an import to a table calls, over one table of wines. `onWrite` is given the count of writes
// so far, this one included, and answers in place of the table when it returns a reply.
final class Cellar: Sendable {
    static let item = "01900000-0000-7000-8000-00000000c0de"
    static let rows = "/items/\(item)/tables/wines/rows"
    static let columns = """
        {"name":{"type":"string","label":"Name","required":true},"vintage":{"type":"integer","label":"Vintage"},\
        "note":{"type":"string","label":"Note"}}
        """

    private struct State {
        var rows: [(id: String, values: String)]
        var writes = 0
    }

    let scripted = ScriptedAuthServer()
    private let state: Mutex<State>

    init(
        rows: [(id: String, values: String)] = [],
        onWrite: @escaping @Sendable (Int) -> ScriptedAuthServer.Reply? = { _ in nil }
    ) {
        state = Mutex(State(rows: rows))
        scripted.answer { [unowned self] request in
            switch (request.method, request.path) {
            case ("GET", "/items/\(Self.item)"):
                return jsonReply(#"{"item":{"id":"\#(Self.item)","type":"user.cellar"}}"#)
            case ("GET", "/types/user.cellar"):
                return jsonReply(#"{"id":"user.cellar","tables":{"wines":{"columns":\#(Self.columns)}}}"#)
            case ("GET", Self.rows):
                let held = self.state.withLock { $0.rows }
                let data = held.map { #"{"id":"\#($0.id)","values":\#($0.values)}"# }.joined(separator: ",")
                return jsonReply(#"{"data":[\#(data)],"next_cursor":null}"#)
            case ("POST", Self.rows):
                let count = self.state.withLock { state -> Int in
                    state.writes += 1
                    return state.writes
                }
                if let reply = onWrite(count) { return reply }
                return self.state.withLock { state in
                    let operations = request.json["operations"] as? [[String: Any]] ?? []
                    var results: [String] = []
                    for operation in operations {
                        let id = operation["id"] as? String ?? ""
                        let values = operation["values"] ?? [:]
                        let data =
                            (try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])) ?? Data()
                        let text = String(decoding: data, as: UTF8.self)
                        let at = state.rows.firstIndex { $0.id == id }
                        if let at { state.rows[at].values = text } else { state.rows.append((id, text)) }
                        results.append(#"{"id":"\#(id)","outcome":"\#(at == nil ? "created" : "replaced")"}"#)
                    }
                    return jsonReply(#"{"batch":"b\#(count)","results":[\#(results.joined(separator: ","))]}"#)
                }
            default:
                return jsonReply(404, #"{"error":{"code":"not_found","message":"no such route"}}"#)
            }
        }
    }

    var stored: [(id: String, values: String)] { state.withLock { $0.rows } }
    var writes: [ScriptedAuthServer.Request] { scripted.requests.filter { $0.method == "POST" } }

    func server(refreshToken: String? = nil) throws -> Server {
        try transferServer(scripted, refreshToken: refreshToken)
    }
}

func wines(_ count: Int) -> String {
    "Name,Vintage\n" + (1...count).map { "Wine \($0),\(2000 + $0 % 20)\n" }.joined()
}
