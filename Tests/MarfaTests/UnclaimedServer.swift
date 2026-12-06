import Foundation
import Testing

@testable import Marfa

/// A throwaway `marfa-server` that nobody has claimed, with the setup code its log prints.
final class UnclaimedServer: @unchecked Sendable {
    let url: URL
    let code: String
    private let process: Process
    private let state: URL

    private init(url: URL, code: String, process: Process, state: URL) {
        self.url = url
        self.code = code
        self.process = process
        self.state = state
    }

    static var binary: URL? {
        let environment = ProcessInfo.processInfo.environment
        if let named = environment["MARFA_SERVER_BIN"] { return URL(filePath: named) }
        return OwnServer.monorepo?.appending(path: "core/target/release/marfa-server")
    }

    static func boot() async throws -> UnclaimedServer {
        let binary = try #require(binary, "set MARFA_SERVER_BIN or MARFA_MONOREPO to a built marfa-server")
        let manager = FileManager.default
        let state = URL(filePath: "/private/tmp").appending(path: "marfa-unclaimed-\(UUID().uuidString.prefix(8))")
        try manager.createDirectory(
            at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let log = state.appending(path: "server.log")
        manager.createFile(atPath: log.path, contents: nil)

        // No setting of the developer's shell about telemetry or the server reaches this one.
        var environment = ProcessInfo.processInfo.environment.filter {
            !["OTEL_", "MARFA_"].contains(where: $0.key.hasPrefix)
        }
        environment["MARFA_DATABASE_PATH"] = state.appending(path: "marfa.db").path
        environment["MARFA_BLOB_PATH"] = state.appending(path: "blobs").path
        environment["MARFA_PORT"] = "0"
        environment["MARFA_LISTEN_HOST"] = "127.0.0.1"
        environment["MARFA_CLOUD_URL"] = "http://127.0.0.1:9"
        environment["MARFA_CONTROL_SOCKET"] = state.appending(path: "c.sock").path

        let process = Process()
        process.executableURL = binary
        process.currentDirectoryURL = state
        process.environment = environment
        let output = try FileHandle(forWritingTo: log)
        process.standardOutput = output
        process.standardError = output
        try process.run()

        let ports = /Marfa server listening on port ([0-9]+)/
        let codes = /setup code: ([A-Z2-7]{5}(?:-[A-Z2-7]{5}){4})/
        for _ in 0..<240 {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            if let port = text.firstMatch(of: ports)?.1, let code = text.firstMatch(of: codes)?.1,
                let url = URL(string: "http://127.0.0.1:\(port)")
            {
                return UnclaimedServer(
                    url: url, code: String(code), process: process, state: state)
            }
            guard process.isRunning else { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        process.terminate()
        process.waitUntilExit()
        try? manager.removeItem(at: state)
        throw UnclaimedServerFailure()
    }

    func end() {
        process.terminate()
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: state)
    }
}

struct UnclaimedServerFailure: Error {}
