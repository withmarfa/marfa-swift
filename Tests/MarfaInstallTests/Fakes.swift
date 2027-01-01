#if os(macOS)
import Foundation
import Marfa
import MarfaTestSupport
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

    init(
        _ script: @escaping @Sendable (ProgramRun) -> Scripted = { run in
            run.arguments.starts(with: ["server", "install"]) ? .json(installReport) : Scripted()
        }
    ) {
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

// One release of Marfa and of the connector host, as GitHub serves its files; a file it does not carry answers 404.
struct FakeRelease: Sendable {
    var version = "0.0.137"
    var script = Data("#!/bin/sh\necho marfa\n".utf8)
    var hostScript = Data("#!/bin/sh\necho host\n".utf8)
    var proof = Data(#"{"mediaType":"application/vnd.dev.sigstore.bundle.v0.3+json"}"#.utf8)
    var answers: [String: Result<Data, FetchFailure>] = [:]
    // What a `HEAD` request for the newest release ends at, when not this release's tag.
    var latest: Result<URL, FetchFailure>?

    var checksums: Data {
        Data(
            """
            \(String(repeating: "a", count: 64))  marfa-\(version)-darwin-arm64.tar.gz
            \(sha256Hex(of: script))  marfa-\(version)-install.sh

            """.utf8)
    }

    var hostChecksums: Data {
        Data("\(String(repeating: "b", count: 64))  marfa-connector-host-\(version)-darwin-arm64.tar.gz\n".utf8)
    }

    var checksumsDigest: FileDigest { FileDigest(name: "marfa-\(version)-checksums.txt", of: checksums) }
    var hostChecksumsDigest: FileDigest { FileDigest(name: "checksums.txt", of: hostChecksums) }

    func answer(_ address: URL) -> Result<Data, FetchFailure> {
        if let answer = answers[address.lastPathComponent] { return answer }
        let marfa = "/withmarfa/marfa/releases/download/v\(version)/"
        let plugins = "/withmarfa/plugins/releases/download/v\(version)/"
        let files: [String: Data] = [
            marfa + "marfa-\(version)-checksums.txt": checksums,
            marfa + "marfa-\(version)-checksums.txt.sigstore.json": proof,
            marfa + "marfa-\(version)-install.sh": script,
            plugins + "checksums.txt": hostChecksums,
            plugins + "attestation.sigstore.json": proof,
            plugins + "install-host.sh": hostScript,
        ]
        guard address.host() == "github.com", let file = files[address.path(percentEncoded: false)] else {
            return .failure(.status(404, address))
        }
        return .success(file)
    }

    func newest(_ address: URL) -> Result<URL, FetchFailure> {
        latest ?? .success(address.deletingLastPathComponent().appending(path: "tag/v\(version)"))
    }
}

extension ProofDownload {
    static let withoutWaiting = ProofDownload(sleep: { _ in })
}

extension FetchFailure {
    static func status(_ status: Int, _ address: URL) -> FetchFailure {
        FetchFailure(cause: .status(status), reason: "\(address.absoluteString) answered \(status).")
    }

    static let offline = FetchFailure(cause: .unreachable, reason: "offline")
    static let tooLarge = FetchFailure(cause: .tooLarge, reason: "too large")
}

final class FakeFetcher: FileFetcher {
    struct Request: Sendable, Hashable {
        let address: URL
        // `nil` for a `HEAD` request.
        let limit: Int?
    }

    private let answer: @Sendable (URL) -> Result<Data, FetchFailure>?
    private let newest: @Sendable (URL) -> Result<URL, FetchFailure>
    private let seen = Mutex<[Request]>([])

    init(_ release: FakeRelease = FakeRelease()) {
        answer = { release.answer($0) }
        newest = { release.newest($0) }
    }

    // `answer` gives `nil` to hang until the task is canceled.
    init(_ answer: @escaping @Sendable (URL) -> Result<Data, FetchFailure>?) {
        self.answer = answer
        newest = { FakeRelease().newest($0) }
    }

    var requests: [Request] { seen.withLock { $0 } }
    var fetched: [URL] { requests.map(\.address) }
    func tries(of file: String) -> Int { fetched.count { $0.lastPathComponent == file } }
    var downloaded: [URL] { requests.filter { $0.limit != nil }.map(\.address) }

    func fetch(_ address: URL, limit: Int, timeLimit: Duration) async -> Result<Data, FetchFailure> {
        seen.withLock { $0.append(Request(address: address, limit: limit)) }
        if let answer = answer(address) { return answer }
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        return .failure(FetchFailure(cause: .canceled, reason: "The download was canceled."))
    }

    func destination(of address: URL, timeLimit: Duration) async -> Result<URL, FetchFailure> {
        seen.withLock { $0.append(Request(address: address, limit: nil)) }
        return newest(address)
    }
}

// Holds a proof as the core does: only when it names `file` at the release's real checksum file, answering the files
// a real proof of the release names.
final class FakeChecker: ProofChecker {
    struct Check: Sendable, Hashable {
        let repository: ReleaseRepository
        let release: String
        let bundle: Data
        let file: FileDigest
    }

    private let release: FakeRelease
    private let refusal: String?
    private let seen = Mutex<[Check]>([])

    init(_ release: FakeRelease = FakeRelease(), refusing refusal: String? = nil) {
        self.release = release
        self.refusal = refusal
    }

    var checks: [Check] { seen.withLock { $0 } }

    func provenFiles(_ repository: ReleaseRepository, release version: String, bundle: Data, covering file: FileDigest)
        throws(ProofRefusal) -> [FileDigest]
    {
        seen.withLock { $0.append(Check(repository: repository, release: version, bundle: bundle, file: file)) }
        if let refusal { throw ProofRefusal(reason: refusal) }
        let named: [FileDigest] =
            switch repository {
            case .marfa:
                [release.checksumsDigest, FileDigest(name: "marfa-\(version)-darwin-arm64.tar.gz", sha256: "")]
            case .plugins:
                [release.hostChecksumsDigest, FileDigest(name: "install-host.sh", of: release.hostScript)]
            }
        guard version == release.version, named.contains(file) else {
            throw ProofRefusal(reason: "GitHub's proof of release \(version)'s origin does not name this \(file.name).")
        }
        return named
    }
}

extension LocalMarfa {
    init(configuration: InstallConfiguration, runner: any ProgramRunner, fetcher: any FileFetcher) {
        self.init(
            configuration: configuration, runner: runner, fetcher: fetcher, checker: FakeChecker(),
            proofDownload: .withoutWaiting)
    }
}

extension LocalConnectorHost {
    init(configuration: InstallConfiguration, runner: any ProgramRunner, fetcher: any FileFetcher) {
        self.init(
            configuration: configuration, runner: runner, fetcher: fetcher, checker: FakeChecker(),
            proofDownload: .withoutWaiting)
    }
}

final class Recorded<Value: Sendable>: Sendable {
    private let values = Mutex<[Value]>([])
    var all: [Value] { values.withLock { $0 } }
    func add(_ value: Value) { values.withLock { $0.append(value) } }
}

extension LocalConnectorHost {
    func checkAndInstall(link: URL = URL(filePath: "/")) async throws(InstallFailure) {
        try await install(checkRelease(), link: link)
    }
}

func temporaryRoot() throws -> URL {
    let root = TestRun.folder.appending(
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
func launchAgent(name: String, marfa: String, launcher: String? = nil, dir: String, in folder: URL) throws {
    func xml(_ text: String) -> String {
        text.replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;")
    }
    let arguments = (Array(launcher.map { [$0] } ?? []) + [marfa, "server", "run", "--dir", dir])
        .map { "\t\t<string>\(xml($0))</string>\n" }.joined()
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

// An install in `<root>/marfa-server` that starts at login with the programs in `<root>/bin`.
func installed(_ root: URL, name: String) throws {
    try installSettings(root, name: name)
    try launchAgent(
        name: name, marfa: root.appending(path: "bin/marfa").path, dir: root.appending(path: "marfa-server").path,
        in: launchAgents(root))
}

// The install that `installed` makes, as `status(showing:)` gives it, with the `marfa` that runs it in place.
func shown(_ root: URL, name: String = "marfa") throws -> FoundMarfa {
    try installed(root, name: name)
    let marfa = root.appending(path: "bin/marfa")
    if !exists(marfa) { try programs(root, ["marfa"]) }
    return FoundMarfa(
        folder: root.appending(path: "marfa-server", directoryHint: .isDirectory), name: name, program: marfa,
        release: "0.0.137", isFromHomebrew: false, log: configuration(root).log(of: name))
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
