#if os(macOS)
import Foundation
import Marfa
import Synchronization

/// Marfa on this Mac: installs it with Marfa's own install script and command line, and starts, stops, upgrades and
/// removes it.
///
/// The server runs as a LaunchAgent from the programs in ``InstallConfiguration/programs``, never from inside the app,
/// and keeps running when the app quits. Updating a running Marfa is the server's own job: ask it with `MarfaAPI`'s
/// `updateStatus` and `startUpdate`.
///
/// Each call runs a program and waits for it. Canceling the task stops that program and every process it started.
public struct LocalMarfa: Sendable {
    /// A step of ``install(progress:)``, reported as it begins.
    public enum Progress: Sendable, Hashable {
        /// Finding the release, then fetching and checking its install script, then the script downloading it.
        case downloading(release: String?)
        /// Checking the release and putting the programs in place.
        case installing(release: String?)
        /// Setting up and starting the server, which can take two minutes and reports nothing until it is done.
        case starting
        /// A warning, such as that the release's proof could not be fetched, or one the install script gave, without its
        /// `Warning: `.
        case warning(String)
    }

    /// Whether Marfa is installed in ``InstallConfiguration/serverFolder``.
    public enum Status: Sendable, Hashable {
        case notInstalled
        case installed(ServerStatus)
        /// The folder keeps an install's data and settings, but the install has no LaunchAgent, so it cannot start: it
        /// was removed with ``LocalMarfa/remove()``, or its install stopped first. ``LocalMarfa/install(progress:)``
        /// brings it back.
        case removedKeepingData
    }

    public let configuration: InstallConfiguration
    let runner: any ProgramRunner
    let fetcher: any FileFetcher
    let checker: any ProofChecker
    let proofDownload: ProofDownload
    var limits = Limits()

    struct Limits: Sendable {
        var fetch: Duration = .seconds(60)
        var script: Duration = .seconds(900)
        var serverInstall: Duration = .seconds(300)
        var command: Duration = .seconds(180)
        var checksumBytes = 64 << 10
        var scriptBytes = 1 << 20
    }

    public init(configuration: InstallConfiguration = InstallConfiguration()) {
        self.init(
            configuration: configuration, runner: SpawnedPrograms(), fetcher: DownloadedFiles(),
            checker: CoreReleaseProof())
    }

    init(
        configuration: InstallConfiguration, runner: any ProgramRunner, fetcher: any FileFetcher,
        checker: any ProofChecker, proofDownload: ProofDownload = ProofDownload()
    ) {
        self.configuration = configuration
        self.runner = runner
        self.fetcher = fetcher
        self.checker = checker
        self.proofDownload = proofDownload
    }

    /// Installs the newest release, or ``InstallConfiguration/release``, and starts the server, which only this Mac
    /// reaches, at `http://localhost:<port>`.
    ///
    /// The report's ``InstallReport/setupURL`` claims the new instance; once it has an owner, the report has none.
    /// Running it again on an install keeps its data, secrets, name and port, and gives a new link while it has no
    /// owner. Once the programs are of another release than the install, it is refused at
    /// ``InstallFailure/Stage/starting``: ``upgrade()`` moves the install.
    public func install(progress: @escaping @Sendable (Progress) -> Void = { _ in }) async throws(InstallFailure)
        -> InstallReport
    {
        try await installPrograms(progress: progress)
        progress(.starting)
        var arguments = [
            "server", "install", "--access", "local", "--json", "--yes", "--dir", configuration.serverFolder.plainPath,
            "--name", configuration.name,
        ]
        if let port = configuration.port { arguments += ["--port", String(port)] }
        if !configuration.autostart { arguments.append("--no-autostart") }
        let installed = try await marfa(arguments, stage: .starting, timeLimit: limits.serverInstall)
        return try decode(installed, stage: .starting, what: "marfa server install")
    }

    /// Installs the programs of the newest release, or ``InstallConfiguration/release``, without touching the server.
    ///
    /// A running server keeps running on the programs it started from, but once they are replaced it is not started
    /// again on them: ``upgrade()`` moves the install to their release first.
    public func installPrograms(progress: @escaping @Sendable (Progress) -> Void = { _ in })
        async throws(InstallFailure)
    {
        progress(.downloading(release: nil))
        let release = try await release(of: .marfa, configured: configuration.release)
        progress(.downloading(release: release))
        let checksumsName = ReleaseRepository.marfa.checksums(release)
        let checksums = try await download(checksumsName, of: release, from: .marfa, limit: limits.checksumBytes)
        let listed = listedDigests(of: ReleaseRepository.marfa.installScript(release), in: checksums)
        guard listed.count == 1 else { throw .noInstallScript(.marfa, release) }
        let script = try await installScript(of: release, from: .marfa)
        guard sha256Hex(of: script) == listed[0] else {
            throw .scriptMismatch(.marfa, release, against: "the checksum file")
        }
        var environment = ["MARFA_INSTALL_DIR": configuration.programs.plainPath, "MARFA_VERSION": release]
        let downloaded = await downloadProof(of: release, from: .marfa)
        if case .failure(let failure) = downloaded, failure.isUnavailable, !configuration.requireReleaseProof {
            progress(
                .warning(
                    "The proof of who made Marfa release \(release) could not be fetched, so its install script runs "
                        + "checked only against the release's own checksum file. \(failure.reason)"))
        } else {
            let bundle = try proof(downloaded, of: release, from: .marfa)
            let proven = FileDigest(name: checksumsName, of: checksums)
            _ = try provenFiles(bundle, of: release, from: .marfa, covering: proven)
            environment["MARFA_CHECKSUMS_SHA256"] = proven.sha256
        }
        let folder = try privateFolder(.downloading)
        let file = try write(script, named: "install.sh", in: folder, .downloading)
        let watcher = ScriptProgress(progress, announced: release)
        let ran = try await run(
            ProgramRun(
                executable: URL(filePath: "/bin/sh"), arguments: [file.plainPath],
                environment: configuration.environment(environment, path: InstallConfiguration.scriptPath),
                timeLimit: limits.script),
            stage: .downloading, line: watcher.read)
        withExtendedLifetime(folder) {}
        for warning in warnings(in: ran.errors) { progress(.warning(warning)) }
        if let failure = InstallFailure.of(
            ran, stage: watcher.stage, program: "The install script",
            refusal: { Refusal.plain($0, prefix: "marfa install: ") })
        {
            throw failure
        }
    }

    /// A new one-time link that claims the instance, or `nil` once it has an owner.
    ///
    /// Earlier links keep working until they expire. The server must be running.
    public func setupLink() async throws(InstallFailure) -> SetupLink? {
        let arguments = ["--socket", configuration.socket.plainPath, "setup", "open", "--no-browser", "--json"]
        let ran = try await runMarfa(arguments, stage: .setupLink, timeLimit: limits.command)
        if case .exited(let status) = ran.end, status != 0 {
            let said = Refusal.commandLine(ran)
            if said.code == "owner_exists" || said.serverCode == "owner_exists" { return nil }
        }
        if let failure = InstallFailure.of(
            ran, stage: .setupLink, program: "marfa setup open", refusal: Refusal.commandLine)
        {
            throw failure
        }
        return try decode(ran, stage: .setupLink, what: "marfa setup open")
    }

    /// How the install is, or ``Status/notInstalled`` when ``InstallConfiguration/serverFolder`` holds none.
    public func status() async throws(InstallFailure) -> Status {
        if let name = installedName, !hasServerAgent(named: name) { return .removedKeepingData }
        guard FileManager.default.fileExists(atPath: configuration.marfa.plainPath) else {
            if hasInstall {
                throw InstallFailure(
                    stage: .status, kind: .notStarted,
                    reason: "\(configuration.marfa.plainPath) is missing, so the install cannot be read.")
            }
            return .notInstalled
        }
        let ran = try await runMarfa(
            ["server", "status", "--json", "--dir", configuration.serverFolder.plainPath], stage: .status,
            timeLimit: limits.command)
        if case .exited(2) = ran.end, Refusal.commandLine(ran).reason.hasPrefix("no install in ") {
            return .notInstalled
        }
        if let failure = InstallFailure.of(
            ran, stage: .status, program: "marfa server status", refusal: Refusal.commandLine)
        {
            throw failure
        }
        return .installed(try decode(ran, stage: .status, what: "marfa server status"))
    }

    /// Starts the server if it is not running.
    public func start() async throws(InstallFailure) {
        try await lifecycle("start", stage: .start)
    }

    /// Stops the server, keeping its service, data and settings.
    ///
    /// A server that starts at login starts again then.
    public func stop() async throws(InstallFailure) {
        try await lifecycle("stop", stage: .stop)
    }

    /// Stops the server and starts it again, so it reads `marfa.env` anew.
    public func restart() async throws(InstallFailure) {
        try await lifecycle("restart", stage: .restart)
    }

    /// Moves the install to the release of the programs in ``InstallConfiguration/programs``, after
    /// ``installPrograms(progress:)`` replaced them.
    ///
    /// The command line first asks the new release whether it opens the install's database. When it does not, the
    /// service and the database stay as they were. When it can, it puts back the programs that last ran, so the
    /// server goes on serving that release, or the next start runs it, and it never restarts the server.
    ///
    /// When it cannot put them back, the refusal says why and how to install the earlier release. A database it
    /// upgrades is first copied beside it as `marfa.db.before-upgrade`.
    @discardableResult
    public func upgrade() async throws(InstallFailure) -> UpgradeReport {
        let ran = try await marfa(
            ["server", "upgrade", "--json", "--dir", configuration.serverFolder.plainPath], stage: .upgrade,
            timeLimit: limits.serverInstall)
        return try decode(ran, stage: .upgrade, what: "marfa server upgrade")
    }

    /// Takes Marfa off this Mac: stops the server, removes its service, and deletes `marfa-server` and `cloudflared`
    /// from ``InstallConfiguration/programs`` unless another install runs from that folder.
    ///
    /// It deletes with them the programs `marfa server run` kept for this install, `.marfa.ran.<name>`,
    /// `.marfa-server.ran.<name>`, `.cloudflared.ran.<name>` and any `.<program>.ran.<name>.<pid>`, even when it keeps
    /// the programs. It never touches the files kept for another install in the folder.
    ///
    /// It keeps the data, `marfa.env` with the secrets the data needs, and the logs, so installing again brings back the
    /// same instance, and ``status()`` reports ``Status/removedKeepingData``. It keeps the `marfa` command line too.
    ///
    /// Another install is one whose LaunchAgent in `Library/LaunchAgents` runs from the same folder, or whose
    /// LaunchAgent there cannot be read; one that does not start at login keeps its LaunchAgent in its own folder, so it
    /// is not found.
    @discardableResult
    public func remove() async throws(InstallFailure) -> RemoveReport {
        if FileManager.default.fileExists(atPath: configuration.marfa.plainPath) {
            let ran = try await runMarfa(
                ["server", "uninstall", "--yes", "--json", "--dir", configuration.serverFolder.plainPath],
                stage: .removing, timeLimit: limits.command)
            let noInstall =
                ran.end == .exited(2) && Refusal.commandLine(ran).reason.hasPrefix("no install in ")
            if !noInstall,
                let failure = InstallFailure.of(
                    ran, stage: .removing, program: "marfa server uninstall", refusal: Refusal.commandLine)
            {
                throw failure
            }
        } else if hasInstall {
            throw InstallFailure(
                stage: .removing, kind: .notStarted,
                reason: "\(configuration.marfa.plainPath) is missing, so the server's service cannot be removed.")
        }
        let others = installsSharingPrograms()
        let shared = ["marfa-server", "cloudflared"]
        let present = shared.filter {
            FileManager.default.fileExists(atPath: configuration.programs.appending(path: $0).plainPath)
        }
        let deleted = try delete((others.isEmpty ? shared : []) + keptProgramFiles())
        return RemoveReport(deleted: deleted, kept: others.isEmpty ? [] : present, keptFor: others)
    }

    private func delete(_ programs: [String]) throws(InstallFailure) -> [String] {
        var deleted: [String] = []
        for program in programs {
            let file = configuration.programs.appending(path: program, directoryHint: .notDirectory)
            do {
                try FileManager.default.removeItem(at: file)
                deleted.append(program)
            } catch CocoaError.fileNoSuchFile {
                continue
            } catch {
                throw InstallFailure(
                    stage: .removing, kind: .refused,
                    reason: "\(file.plainPath) could not be deleted: \(error.localizedDescription)")
            }
        }
        return deleted
    }

    // The programs `marfa server run` kept for this install: `.<program>.ran.<name>`, and `.<program>.ran.<name>.<pid>`
    // while a start is unproven. Install names hold no dot, so another install's files never match.
    private func keptProgramFiles() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: configuration.programs.plainPath)) ?? []
        return names.filter { file in
            ["marfa", "marfa-server", "cloudflared"].contains { program in
                let own = ".\(program).ran.\(configuration.name)"
                guard file.hasPrefix(own) else { return false }
                let pid = file.dropFirst(own.count)
                return pid.isEmpty
                    || (pid.hasPrefix(".") && pid.count > 1 && pid.dropFirst().allSatisfy(\.isASCII)
                        && pid.dropFirst().allSatisfy(\.isNumber))
            }
        }.sorted()
    }

    private var hasInstall: Bool {
        FileManager.default.fileExists(atPath: configuration.serverFolder.appending(path: ".env").plainPath)
    }

    // The name `marfa server install` wrote in `.env`, for a native install; `uninstall` keeps the file.
    private var installedName: String? {
        let file = configuration.serverFolder.appending(path: ".env", directoryHint: .notDirectory)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            if values[key] == nil {
                values[key] = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
        }
        guard values["MARFA_RUNTIME"] != "docker", let name = values["MARFA_NAME"], !name.isEmpty else { return nil }
        return name
    }

    // Where `launchd.rs` writes an install's LaunchAgent: `Library/LaunchAgents` when it starts at login, else its folder.
    private func hasServerAgent(named name: String) -> Bool {
        [configuration.launchAgents, configuration.serverFolder].contains {
            FileManager.default.fileExists(atPath: ServerAgent.file(named: name, in: $0).plainPath)
        }
    }

    // An install whose LaunchAgent cannot be read may run from these programs, so it counts as sharing them.
    private func installsSharingPrograms() -> [String] {
        let folder = configuration.launchAgents
        guard let agents = ServerAgent.all(in: folder) else { return [folder.plainPath] }
        let programs = realPath(configuration.programs.plainPath) ?? configuration.programs.plainPath
        let ours = realPath(configuration.serverFolder.plainPath) ?? configuration.serverFolder.plainPath
        let ourLabel = ServerAgent.prefix + configuration.name
        let sharing = agents.read.filter {
            (realPath($0.folder) ?? $0.folder) != ours && $0.programsFolder == programs
        }.map(\.label)
        return (sharing + agents.unreadable.filter { $0 != ourLabel }).sorted()
    }

    private func lifecycle(_ command: String, stage: InstallFailure.Stage) async throws(InstallFailure) {
        _ = try await marfa(
            ["server", command, "--json", "--dir", configuration.serverFolder.plainPath], stage: stage,
            timeLimit: limits.serverInstall)
    }

    private func marfa(_ arguments: [String], stage: InstallFailure.Stage, timeLimit: Duration)
        async throws(InstallFailure) -> ProgramResult
    {
        let ran = try await runMarfa(arguments, stage: stage, timeLimit: timeLimit)
        if let failure = InstallFailure.of(ran, stage: stage, program: "marfa", refusal: Refusal.commandLine) {
            throw failure
        }
        return ran
    }

    // The LaunchAgent runs the `marfa` path that ran `server install`, so it is always the configured one.
    private func runMarfa(_ arguments: [String], stage: InstallFailure.Stage, timeLimit: Duration)
        async throws(InstallFailure) -> ProgramResult
    {
        try await run(
            ProgramRun(
                executable: configuration.marfa, arguments: arguments,
                environment: configuration.environment(["MARFA_NO_KEYCHAIN": "1"]), timeLimit: timeLimit),
            stage: stage)
    }

    func run(_ program: ProgramRun, stage: InstallFailure.Stage, line: @escaping @Sendable (String) -> Void = { _ in })
        async throws(InstallFailure) -> ProgramResult
    {
        do {
            return try await runner.run(program, line: line)
        } catch {
            throw .notStarted(error, stage: stage)
        }
    }

    func privateFolder(_ stage: InstallFailure.Stage) throws(InstallFailure) -> PrivateFolder {
        do {
            return try PrivateFolder()
        } catch {
            throw InstallFailure(
                stage: stage, kind: .notStarted, reason: "No private folder could be made for the script: \(error)")
        }
    }

    func write(_ script: Data, named name: String, in folder: PrivateFolder, _ stage: InstallFailure.Stage)
        throws(InstallFailure) -> URL
    {
        do {
            return try folder.write(script, named: name)
        } catch {
            throw InstallFailure(
                stage: stage, kind: .notStarted, reason: "The script could not be saved: \(error)")
        }
    }
}

func warnings(in lines: [String]) -> [String] {
    lines.compactMap { $0.hasPrefix("Warning: ") ? String($0.dropFirst("Warning: ".count)) : nil }
}

func decode<T: Decodable>(_ ran: ProgramResult, stage: InstallFailure.Stage, what: String) throws(InstallFailure) -> T {
    do {
        return try JSONDecoder().decode(T.self, from: Data(ran.outputText.utf8))
    } catch {
        let printed = ran.outputText.trimmingCharacters(in: .whitespacesAndNewlines)
        throw InstallFailure(
            stage: stage, kind: .unreadable, exitStatus: 0,
            reason: printed.isEmpty
                ? "\(what) finished but printed nothing."
                : "\(what) finished but printed an answer this app cannot read: \(printed.prefix(200))")
    }
}

// `install.sh` prints `Downloading marfa <release> for <os> <arch>...` before it downloads, and every later line comes
// once the archive is down.
private final class ScriptProgress: Sendable {
    private let report: @Sendable (LocalMarfa.Progress) -> Void
    private let announced: String
    private let state = Mutex<(release: String?, stage: InstallFailure.Stage)>((nil, .downloading))

    init(_ report: @escaping @Sendable (LocalMarfa.Progress) -> Void, announced: String) {
        self.report = report
        self.announced = announced
    }

    var stage: InstallFailure.Stage { state.withLock { $0.stage } }

    var read: @Sendable (String) -> Void {
        { [self] line in
            defer { if let warning = warnings(in: [line]).first { report(.warning(warning)) } }
            let words = line.split(separator: " ")
            if line.hasPrefix("Downloading marfa "), words.count > 2 {
                let release = String(words[2])
                state.withLock { $0.release = release }
                if release != announced { report(.downloading(release: release)) }
                return
            }
            let moved = state.withLock { state -> String?? in
                guard state.stage == .downloading, state.release != nil || line.hasPrefix("Installed marfa ") else {
                    return nil
                }
                state.stage = .installing
                if state.release == nil, words.count > 2 { state.release = String(words[2]) }
                return .some(state.release)
            }
            if let moved { report(.installing(release: moved)) }
        }
    }
}
#endif
