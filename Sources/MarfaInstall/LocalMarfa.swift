#if os(macOS)
import Foundation
import Marfa
import Synchronization

/// Marfa on this Mac: installs it with Marfa's own install script and command line, and starts, stops, upgrades and
/// removes it.
///
/// A server this installs runs as a LaunchAgent from the programs in ``InstallConfiguration/programs``, never from
/// inside the app, and keeps running when the app quits. Updating a running Marfa is the server's own job: ask it with
/// `MarfaAPI`'s `updateStatus` and `startUpdate`.
///
/// A Marfa that the person set up another way, such as with Homebrew or in a folder of their own, is found too, and a Mac
/// can have several. So each call that acts on one takes the ``FoundMarfa`` that the app showed the person, and runs
/// that Marfa's own programs.
///
/// When its folder, its LaunchAgent or the program that runs it is not as it was, the call changes nothing and throws
/// ``InstallFailure/Kind/marfaChanged``, or ``InstallFailure/Kind/nameInUse(folder:)`` when its name is now that of a
/// Marfa in another folder.
///
/// Each call runs a program and waits for it. Canceling the task stops that program and every process it started.
public struct LocalMarfa: Sendable {
    /// A step of ``install(passingOver:progress:)``, reported as it begins.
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

    /// Whether Marfa is on this Mac.
    public enum Status: Sendable, Hashable {
        case notInstalled
        case installed(FoundMarfa, ServerStatus)
        /// ``InstallConfiguration/serverFolder`` keeps an install's data and settings, but the install has no
        /// LaunchAgent, so it cannot start: it was removed with ``LocalMarfa/remove(_:)``, or its install stopped first.
        /// ``LocalMarfa/install(passingOver:progress:)`` brings it back.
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
    /// When ``status(showing:)`` finds a Marfa on this Mac, it changes nothing and throws
    /// ``InstallFailure/Kind/alreadyInstalled(_:)``, or the failure that says why that Marfa cannot be read.
    ///
    /// A LaunchAgent can outlive its Marfa's folder, and nothing tells a deleted folder from one on a disk that is not
    /// connected. When the person wants a new Marfa all the same, give each ``InstallFailure/Kind/installMissing(_:)``
    /// that they were shown as `missing`. Its LaunchAgent stays, and runs that Marfa if the folder returns.
    ///
    /// One whose folder is there again stops the install, and so does one under another name in the folder that the
    /// new install takes. When one has the new install's name and its folder, `marfa server install` refuses, with the
    /// programs already in place: give the new install another ``InstallConfiguration/name`` and
    /// ``InstallConfiguration/serverFolder``.
    ///
    /// Throws ``InstallFailure/Kind/nameInUse(folder:)`` when a LaunchAgent of the new install's name runs another
    /// folder, whether or not that folder is there.
    ///
    /// The report's ``InstallReport/setupURL`` claims the new instance; once it has an owner, the report has none.
    ///
    /// Installing in the folder that ``remove(_:)`` kept goes on with the same Marfa, under the name it had. A release
    /// that cannot open its data is refused at ``InstallFailure/Stage/starting``, with its programs already in place.
    ///
    /// - Warning: After the removal of a Marfa from another folder than ``InstallConfiguration/serverFolder``, this starts
    ///   a new, empty Marfa, and nothing on this Mac says where the kept data is. To go on with that Marfa, set
    ///   ``InstallConfiguration/serverFolder`` to the report's ``RemoveReport/keptFolder``.
    public func install(
        passingOver missing: [FoundMarfa] = [], progress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async throws(InstallFailure) -> InstallReport {
        if let found = try await look(.downloading, passingOver: missing).found { throw .alreadyInstalled(found) }
        try refuseNameInUse(configuration.name, for: configuration.serverFolder, .downloading)
        try await installPrograms(in: configuration.programs, progress: progress)
        progress(.starting)
        var arguments = [
            "server", "install", "--access", "local", "--json", "--yes", "--dir", configuration.serverFolder.plainPath,
            "--name", newName,
        ]
        if let port = configuration.port { arguments += ["--port", String(port)] }
        if !configuration.autostart { arguments.append("--no-autostart") }
        // The download can take minutes, in which another Marfa can take the name.
        try refuseNameInUse(configuration.name, for: configuration.serverFolder, .starting)
        let installed = try succeeded(
            await run(configuration.marfa, arguments, stage: .starting, timeLimit: limits.serverInstall),
            stage: .starting)
        return try decode(installed, stage: .starting, what: "marfa server install")
    }

    /// Installs the programs of the newest release, or ``InstallConfiguration/release``, without touching the server.
    ///
    /// A running server keeps running on the programs it started from, but once they are replaced it is not started
    /// again on them: ``upgrade(_:)`` moves the install to their release first.
    ///
    /// They go in the folder that `marfa` runs from, or ``InstallConfiguration/programs`` when its own are missing. Any
    /// other Marfa that runs from that folder gets them too. Throws
    /// ``InstallFailure/Kind/ownedByHomebrew(_:command:)`` when they are Homebrew's.
    public func installPrograms(
        for marfa: FoundMarfa, progress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async throws(InstallFailure) {
        let place = try target(marfa, .downloading)
        try refuseUpgradingHomebrew(place, .downloading)
        let programs =
            place.isMissingProgram ? configuration.programs : place.program.deletingLastPathComponent()
        try await installPrograms(in: programs, for: marfa, progress: progress)
    }

    private func installPrograms(
        in programs: URL, for marfa: FoundMarfa? = nil, progress: @escaping @Sendable (Progress) -> Void
    ) async throws(InstallFailure) {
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
        var environment = ["MARFA_INSTALL_DIR": programs.plainPath, "MARFA_VERSION": release]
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
        // The download can take minutes, in which the Marfa can change.
        if let marfa { _ = try target(marfa, .downloading) }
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
    public func setupLink(for marfa: FoundMarfa) async throws(InstallFailure) -> SetupLink? {
        let place = try target(marfa, .setupLink)
        let socket = InstallConfiguration.socket(in: place.folder)
        let arguments = ["--socket", socket.plainPath, "setup", "open", "--no-browser", "--json"]
        let ran = try await runMarfa(place, arguments, stage: .setupLink, timeLimit: limits.command)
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

    /// Finds the Marfa on this Mac and says how it is.
    ///
    /// Give it the Marfa that the app already shows, and it keeps to that one for as long as its LaunchAgent is there,
    /// even when it cannot be read. Without one, it gives the one in ``InstallConfiguration/serverFolder``.
    ///
    /// When that is the default folder and holds none, it gives one that a LaunchAgent in `Library/LaunchAgents` runs
    /// from a folder of this person's, and prefers one that runs to one that is stopped. It does not find a Marfa in
    /// another folder that does not start at login, which keeps its LaunchAgent in that folder, or one in Docker.
    ///
    /// Throws ``InstallFailure/Kind/installMissing(_:)`` or ``InstallFailure/Kind/programsMissing(_:)`` when what is
    /// left of a Marfa cannot run.
    public func status(showing marfa: FoundMarfa? = nil) async throws(InstallFailure) -> Status {
        try await look(.status, showing: marfa)
    }

    /// Starts the server if it is not running.
    public func start(_ marfa: FoundMarfa) async throws(InstallFailure) {
        try await lifecycle("start", marfa, stage: .start)
    }

    /// Stops the server, keeping its service, data and settings.
    ///
    /// A server that starts at login starts again then.
    public func stop(_ marfa: FoundMarfa) async throws(InstallFailure) {
        try await lifecycle("stop", marfa, stage: .stop)
    }

    /// Stops the server and starts it again, so it reads `marfa.env` anew.
    public func restart(_ marfa: FoundMarfa) async throws(InstallFailure) {
        try await lifecycle("restart", marfa, stage: .restart)
    }

    /// Moves the install to the release of its programs, after ``installPrograms(for:progress:)`` replaced them.
    ///
    /// When its own programs were missing, another program runs it afterward, so call ``status(showing:)`` before the
    /// next call.
    ///
    /// Throws ``InstallFailure/Kind/ownedByHomebrew(_:command:)``, and changes nothing, when they are Homebrew's.
    ///
    /// The command line first asks the new release whether it opens the install's database. When it does not, the
    /// service and the database stay as they were. When it can, it puts back the programs that last ran, so the
    /// server goes on serving that release, or the next start runs it, and it never restarts the server.
    ///
    /// When it cannot put them back, the refusal says why and how to install the earlier release. A database it
    /// upgrades is first copied beside it as `marfa.db.before-upgrade`.
    @discardableResult
    public func upgrade(_ marfa: FoundMarfa) async throws(InstallFailure) -> UpgradeReport {
        let place = try target(marfa, .upgrade)
        try refuseUpgradingHomebrew(place, .upgrade)
        let ran = try await self.marfa(
            place, ["server", "upgrade", "--json", "--dir", place.folder.plainPath], stage: .upgrade,
            timeLimit: limits.serverInstall, orWith: configuration.marfa)
        return try decode(ran, stage: .upgrade, what: "marfa server upgrade")
    }

    /// Takes Marfa off this Mac: stops the server, removes its service, and deletes `marfa-server` and `cloudflared`
    /// when it runs from ``InstallConfiguration/programs`` and no other install does.
    ///
    /// It deletes neither from any other folder, such as Homebrew's.
    ///
    /// Throws ``InstallFailure/Kind/ownedByHomebrew(_:command:)``, and changes nothing, when Homebrew installed the
    /// programs. Its command also removes the `marfa` command line, which a synced folder on this Mac may use. When
    /// another install may run from the programs, the command leaves them in place.
    ///
    /// It also deletes the programs `marfa server run` kept for this install, `.marfa.ran.<name>`,
    /// `.marfa-server.ran.<name>`, `.cloudflared.ran.<name>` and any `.<program>.ran.<name>.<pid>`, even when it keeps
    /// the programs. It never touches the files kept for another install in the folder.
    ///
    /// It keeps the data, `marfa.env` with the secrets the data needs, the logs and the `marfa` command line. Only the
    /// report's ``RemoveReport/keptFolder`` says where the data is: ``status(showing:)`` gives
    /// ``Status/removedKeepingData`` for ``InstallConfiguration/serverFolder`` alone. So show the person that folder, and
    /// keep it for installing again.
    ///
    /// Another install is one whose LaunchAgent in `Library/LaunchAgents` runs from those programs, or whose
    /// LaunchAgent there cannot be read; one that does not start at login keeps its LaunchAgent in its own folder, so it
    /// is not found.
    @discardableResult
    public func remove(_ marfa: FoundMarfa) async throws(InstallFailure) -> RemoveReport {
        let place = try removalTarget(marfa)
        let found = place.found()
        if found.isFromHomebrew {
            let others = installsSharingPrograms(with: place)
            let uninstall = command("uninstall", of: found)
            throw .ownedByHomebrew(
                found, stage: .removing, doing: "remove",
                command: others.isEmpty ? "\(uninstall) && brew uninstall marfa" : uninstall,
                note: others.isEmpty
                    ? " Removing them also removes the `marfa` command line, which a synced folder on this Mac may use."
                    : " The programs stay, because others may run from them: \(others.joined(separator: ", ")).")
        }
        if exists(place.isMissingProgram ? configuration.marfa : place.program) {
            let ran = try await runMarfa(
                place, ["server", "uninstall", "--yes", "--json", "--dir", place.folder.plainPath], stage: .removing,
                timeLimit: limits.command, orWith: configuration.marfa)
            if let failure = InstallFailure.of(
                ran, stage: .removing, program: "marfa server uninstall", refusal: Refusal.commandLine)
            {
                throw failure
            }
        } else {
            throw .programsMissing(found, stage: .removing)
        }
        let ours = realPath(configuration.programs.plainPath)
        guard exists(place.program), place.programs.plainPath == ours else {
            return RemoveReport(keptFolder: place.folder, deleted: [], kept: [], keptFor: [])
        }
        let others = installsSharingPrograms(with: place)
        let shared = ["marfa-server", "cloudflared"]
        let present = shared.filter {
            FileManager.default.fileExists(atPath: place.programs.appending(path: $0).plainPath)
        }
        let deleted = try delete((others.isEmpty ? shared : []) + keptProgramFiles(of: place), from: place.programs)
        return RemoveReport(
            keptFolder: place.folder, deleted: deleted, kept: others.isEmpty ? [] : present, keptFor: others)
    }

    private func refuseUpgradingHomebrew(_ place: Place, _ stage: InstallFailure.Stage) throws(InstallFailure) {
        let found = place.found()
        guard found.isFromHomebrew else { return }
        throw .ownedByHomebrew(
            found, stage: stage, doing: "upgrade",
            command: "brew upgrade marfa && \(command("upgrade", of: found))")
    }

    private func command(_ command: String, of found: FoundMarfa) -> String {
        "\(shellQuoted(found.program.plainPath)) server \(command) --dir \(shellQuoted(found.folder.plainPath))"
    }

    private func delete(_ programs: [String], from folder: URL) throws(InstallFailure) -> [String] {
        var deleted: [String] = []
        for program in programs {
            let file = folder.appending(path: program, directoryHint: .notDirectory)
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
    private func keptProgramFiles(of place: Place) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: place.programs.plainPath)) ?? []
        return names.filter { file in
            ["marfa", "marfa-server", "cloudflared"].contains { program in
                let own = ".\(program).ran.\(place.name)"
                guard file.hasPrefix(own) else { return false }
                let pid = file.dropFirst(own.count)
                return pid.isEmpty
                    || (pid.hasPrefix(".") && pid.count > 1 && pid.dropFirst().allSatisfy(\.isASCII)
                        && pid.dropFirst().allSatisfy(\.isNumber))
            }
        }.sorted()
    }

    // An install whose LaunchAgent cannot be read may run from these programs, so it counts as sharing them.
    private func installsSharingPrograms(with place: Place) -> [String] {
        let folder = configuration.launchAgents
        guard let agents = ServerAgent.all(in: folder) else { return [folder.plainPath] }
        let isHomebrews = isFromHomebrew(place.program)
        let sharing = agents.read.filter {
            programsFolder(of: $0.marfa) == place.programs.plainPath
                || isHomebrews && isFromHomebrew(URL(filePath: $0.marfa, directoryHint: .notDirectory))
        }.map(\.label)
        return (sharing + agents.unreadable).filter { $0 != ServerAgent.prefix + place.name }.sorted()
    }

    private func lifecycle(_ command: String, _ marfa: FoundMarfa, stage: InstallFailure.Stage)
        async throws(InstallFailure)
    {
        let place = try target(marfa, stage)
        _ = try await self.marfa(
            place, ["server", command, "--json", "--dir", place.folder.plainPath], stage: stage,
            timeLimit: limits.serverInstall)
    }

    func marfa(
        _ place: Place, _ arguments: [String], stage: InstallFailure.Stage, timeLimit: Duration,
        orWith standIn: URL? = nil
    ) async throws(InstallFailure) -> ProgramResult {
        try succeeded(
            await runMarfa(place, arguments, stage: stage, timeLimit: timeLimit, orWith: standIn), stage: stage)
    }

    private func succeeded(_ ran: ProgramResult, stage: InstallFailure.Stage) throws(InstallFailure) -> ProgramResult {
        if let failure = InstallFailure.of(ran, stage: stage, program: "marfa", refusal: Refusal.commandLine) {
            throw failure
        }
        return ran
    }

    // `marfa server start` and `upgrade` make the service run the `marfa` that ran them, so only the install's own
    // program runs, or `standIn` for a call that may give it another once its own is gone.
    private func runMarfa(
        _ place: Place, _ arguments: [String], stage: InstallFailure.Stage, timeLimit: Duration,
        orWith standIn: URL? = nil
    ) async throws(InstallFailure) -> ProgramResult {
        var program = place.program
        if place.isMissingProgram {
            guard let standIn, exists(standIn) else { throw .programsMissing(place.found(), stage: stage) }
            program = standIn
        }
        return try await run(program, arguments, stage: stage, timeLimit: timeLimit)
    }

    private func run(_ marfa: URL, _ arguments: [String], stage: InstallFailure.Stage, timeLimit: Duration)
        async throws(InstallFailure) -> ProgramResult
    {
        try await run(
            ProgramRun(
                executable: marfa, arguments: arguments,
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
