#if DEBUG
import Foundation
import MarfaTestSupport
import Marfa
import MarfaTesting
import Synchronization
import Testing

func temporaryStore() -> URL {
    TestRun.folder.appending(path: "marfa-\(UUID()).sqlite")
}

// A missed bound must end the test: the lines after a wait read what it waited for.
// The bound counts this task's turns, about 40 a second on an idle machine, not the time that passed: on a clock, a
// starved process can run out of time before what it waits for has had a turn.
func eventually(
    _ what: String, within seconds: Double = 30, isolation: isolated (any Actor)? = #isolation,
    _ condition: () async throws -> Bool
) async throws {
    var turns = Int(seconds * 40)
    while try await !condition() {
        guard turns > 0 else {
            throw NeverHappened(what: what)
        }
        turns -= 1
        try await Task.sleep(for: .milliseconds(20))
    }
}

struct NeverHappened: Error, CustomStringConvertible {
    let what: String
    var description: String { "never: \(what)" }
}

final class Heard: Sendable {
    private final class Log: Sendable {
        let changes = Mutex<[Change]>([])
    }

    private let log: Log
    private let listening: Task<Void, Never>

    init(_ stream: AsyncStream<Change>) {
        let log = Log()
        self.log = log
        listening = Task {
            for await change in stream { log.changes.withLock { $0.append(change) } }
        }
    }

    deinit { listening.cancel() }

    var all: [Change] { log.changes.withLock { $0 } }

    var locals: [Change] {
        all.filter { if case .local = $0.origin { true } else { false } }
    }
}

enum CopyKind: CaseIterable, Sendable, CustomTestStringConvertible {
    case real
    case fake

    var testDescription: String {
        switch self {
        case .real: "real copy"
        case .fake: "fake copy"
        }
    }

    func open(declaring: [JSONObject] = []) async throws -> WorkingCopy {
        let copy =
            switch self {
            case .real: try await WorkingCopy.open(store: temporaryStore())
            case .fake: try await Self.fake()
            }
        if !declaring.isEmpty { try await copy.declareTypes(declaring) }
        return copy
    }

    static func makeFake() async throws -> FakeCopy {
        let (itemTypes, edgeTypes) = try await builtIn.value
        return WorkingCopy.fake(itemTypes: itemTypes, edgeTypes: edgeTypes)
    }

    private static func fake() async throws -> WorkingCopy {
        try await makeFake().copy
    }

    private static let builtIn = Task {
        let copy = try await WorkingCopy.open(store: temporaryStore())
        let types = (try await copy.catalog.itemTypes(), try await copy.catalog.edgeTypes())
        await copy.close()
        return types
    }
}

enum LiveServer {
    static var server: Server? {
        let environment = ProcessInfo.processInfo.environment
        guard let url = environment["MARFA_API_URL"].flatMap(URL.init(string:)),
            let key = environment["MARFA_API_KEY"]
        else { return nil }
        return try? Server(url: url, key: key)
    }

    static var isRequired: Bool { ProcessInfo.processInfo.environment["MARFA_LIVE_REQUIRED"] != nil }
}
#endif
