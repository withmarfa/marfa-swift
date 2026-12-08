#if os(macOS)
import Foundation
import Synchronization

@testable import MarfaInstall

struct Scripted: Sendable {
    var lines: [String] = []
    var errors: [String] = []
    var end: ProgramResult.End = .exited(0)
    var hangs = false
    var launchFailure: String?
    var during: @Sendable (ProgramRun) -> Void = { _ in }

    static func json(_ text: String) -> Scripted {
        Scripted(lines: text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
    }

    static func refused(_ envelope: String, exit: Int32) -> Scripted {
        Scripted(errors: ["Warning: something said first", envelope], end: .exited(exit))
    }
}

final class FakeRunner: ProgramRunner {
    private let script: Mutex<@Sendable (ProgramRun) -> Scripted>
    private let seen = Mutex<[ProgramRun]>([])

    init(_ script: @escaping @Sendable (ProgramRun) -> Scripted = { _ in Scripted() }) {
        self.script = Mutex(script)
    }

    var runs: [ProgramRun] { seen.withLock { $0 } }

    func run(_ run: ProgramRun, line: @escaping @Sendable (String) -> Void) async throws(LaunchFailure) -> ProgramResult
    {
        seen.withLock { $0.append(run) }
        let scripted = script.withLock { $0 }(run)
        if let message = scripted.launchFailure { throw LaunchFailure(message: message) }
        scripted.during(run)
        for each in scripted.lines { line(each) }
        if scripted.hangs {
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            return ProgramResult(end: .canceled, output: scripted.lines, errors: scripted.errors)
        }
        return ProgramResult(end: scripted.end, output: scripted.lines, errors: scripted.errors)
    }
}

final class FakeFetcher: ScriptFetcher {
    private let answer: @Sendable (URL) -> Result<Data, FetchFailure>?
    private let seen = Mutex<[URL]>([])

    init(
        _ answer: @escaping @Sendable (URL) -> Result<Data, FetchFailure>? = { _ in .success(Data("#!/bin/sh\n".utf8)) }
    ) {
        self.answer = answer
    }

    var fetched: [URL] { seen.withLock { $0 } }

    func fetch(_ address: URL, timeLimit: Duration) async -> Result<Data, FetchFailure> {
        seen.withLock { $0.append(address) }
        if let answer = answer(address) { return answer }
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        return .failure(FetchFailure(reason: "The download was canceled.", canceled: true))
    }
}

final class Recorded<Value: Sendable>: Sendable {
    private let values = Mutex<[Value]>([])
    var all: [Value] { values.withLock { $0 } }
    func add(_ value: Value) { values.withLock { $0.append(value) } }
}

func temporaryRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "mi-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

func configuration(_ root: URL) -> InstallConfiguration {
    var configuration = InstallConfiguration(home: root.appending(path: "home", directoryHint: .isDirectory))
    configuration.programs = root.appending(path: "bin", directoryHint: .isDirectory)
    configuration.serverFolder = root.appending(path: "marfa-server", directoryHint: .isDirectory)
    return configuration
}

// A LaunchAgent as `launchd.rs`'s `Agent::plist` writes it for a native server.
func launchAgent(name: String, marfa: String, dir: String, in folder: URL) throws {
    func xml(_ text: String) -> String {
        text.replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;")
    }
    let arguments = [marfa, "server", "run", "--dir", dir].map { "\t\t<string>\(xml($0))</string>\n" }.joined()
    let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>Label</key>
        \t<string>so.marfa.server.\(name)</string>
        \t<key>ProgramArguments</key>
        \t<array>
        \(arguments)\t</array>
        \t<key>EnvironmentVariables</key>
        \t<dict>
        \t\t<key>PATH</key>
        \t\t<string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
        \t\t<key>MARFA_SERVICE</key>
        \t\t<string>launchd</string>
        \t</dict>
        \t<key>RunAtLoad</key>
        \t<true/>
        </dict>
        </plist>

        """
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(plist.utf8).write(to: folder.appending(path: "so.marfa.server.\(name).plist"))
}

func launchAgents(_ root: URL) -> URL {
    root.appending(path: "home/Library/LaunchAgents", directoryHint: .isDirectory)
}

// The `.env` `marfa server install` writes beside `marfa.env`, which `uninstall` keeps.
func installSettings(_ root: URL, name: String) throws {
    let folder = root.appending(path: "marfa-server", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let settings =
        "MARFA_NAME=\(name)\nMARFA_PORT=8642\nMARFA_ACCESS=local\nMARFA_RUNTIME=native\nMARFA_SERVICE=launchd\n"
    try Data(settings.utf8).write(to: folder.appending(path: ".env"))
    try Data().write(to: folder.appending(path: "marfa.env"))
}

// The report `marfa server install --access local --json --yes` printed for a new install, as `install.rs` writes it.
let installReport = """
    {
      "installed": true,
      "changed": true,
      "dir": "/tmp/mi/marfa-server",
      "name": "marfa-test",
      "release": "0.0.137",
      "runtime": "native",
      "address": "http://localhost:8642",
      "host": "studio",
      "port": 8642,
      "local_address": "http://localhost:8642",
      "access": "local",
      "keep_settings_file": true,
      "settings": "managed",
      "autostart": false,
      "autostart_error": null,
      "backups": {
        "status": "off",
        "reason": "no_backup_destination",
        "say": "No backups are kept: this server has nowhere to put them."
      },
      "claimed": false,
      "setup_url": "http://localhost:8642/setup#handoff=4f1c2a9e0b7d3c6a5e8f1b2d4c6a8e0f2b4d6f8a0c2e4a6b8d0f2a4c6e8a0b2d",
      "setup_expires_at": "2026-12-08T10:05:00.123Z",
      "sign_in_address_left": null
    }
    """

let statusReport = """
    {
      "dir": "/tmp/mi/marfa-server",
      "name": "marfa-test",
      "runtime": "native",
      "release": "0.0.137",
      "running_release": "0.0.137",
      "service": "the launchd agent so.marfa.server.marfa-test",
      "container": null,
      "running": true,
      "answering": true,
      "healthy": true,
      "health": {"http": 200, "status": "ok", "problems": []},
      "backups": {"status": "off", "reason": "no_backup_destination", "say": null},
      "claimed": false,
      "address": "http://localhost:8642",
      "port": 8642,
      "access": "local",
      "settings": "managed",
      "autostart": "off",
      "log": ""
    }
    """
#endif
