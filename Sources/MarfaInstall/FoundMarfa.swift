#if os(macOS)
import Darwin
import Foundation

/// A Marfa that is on this Mac: where it is, which programs run it, and what owns those programs.
public struct FoundMarfa: Sendable, Hashable {
    /// The folder that holds its settings and data.
    public let folder: URL
    /// Its name, which names its LaunchAgent `so.marfa.server.<name>` and its log.
    public let name: String
    /// The `marfa` that runs it, which starts the `marfa-server` beside its own real path.
    public let program: URL
    /// The release it is on, or `nil` when its own `marfa` was not asked or could not say.
    public let release: String?
    /// Whether Homebrew installed ``program``, so that only Homebrew replaces or removes it.
    public let isFromHomebrew: Bool
    /// The server's log.
    public let log: URL

    public init(folder: URL, name: String, program: URL, release: String?, isFromHomebrew: Bool, log: URL) {
        self.folder = folder
        self.name = name
        self.program = program
        self.release = release
        self.isFromHomebrew = isFromHomebrew
        self.log = log
    }
}

// An install's folder, with the LaunchAgent and the program that run it.
struct Place: Sendable {
    enum Standing: Sendable {
        case nothing
        // Settings and data, with no LaunchAgent to run them.
        case removed
        // A LaunchAgent whose folder is gone or holds no install.
        case agentAlone
        case installed
    }

    let folder: URL
    let name: String
    let program: URL
    let programs: URL
    let standing: Standing
    private let hasAgent: Bool
    private let log: URL

    // `program` is what runs it when no LaunchAgent says.
    init(_ folder: URL, in configuration: InstallConfiguration, program unsaid: URL) {
        let settings = InstallSettings(in: folder)
        // Where `launchd.rs` writes a LaunchAgent: `Library/LaunchAgents` when it starts at login, else the folder.
        let places = [configuration.launchAgents, folder]
        let agents = places.flatMap { ServerAgent.all(in: $0)?.read ?? [] }.filter { isSameFolder($0.folder, folder) }
        let agent = agents.first { $0.name == settings?.name } ?? agents.first
        self.folder = folder
        name = agent?.name ?? settings?.name ?? configuration.name
        program = agent.map { URL(filePath: $0.marfa, directoryHint: .notDirectory) } ?? unsaid
        programs = URL(filePath: programsFolder(of: program.plainPath), directoryHint: .isDirectory)
        log = configuration.log(of: name)
        hasAgent = agent != nil
        if let settings {
            let name = name
            let isUnread = places.contains {
                exists(ServerAgent.file(named: name, in: $0)) && ServerAgent.named(name, in: $0) == nil
            }
            standing = hasAgent || settings.isDocker || settings.name == nil || isUnread ? .installed : .removed
        } else {
            standing = hasAgent ? .agentAlone : .nothing
        }
    }

    // Whether what runs it is gone: its LaunchAgent names a program that is not there.
    var isMissingProgram: Bool { (hasAgent || standing == .installed) && !exists(program) }

    // Whether a LaunchAgent is to run it, with or without its folder.
    var hasService: Bool { standing == .installed || standing == .agentAlone }

    // Whether the same LaunchAgent runs the same folder with the same program.
    func isRunAs(_ marfa: FoundMarfa) -> Bool {
        isSameFolder(marfa.folder.plainPath, folder) && name == marfa.name
            && program.plainPath == marfa.program.plainPath
    }

    func found(release: String? = nil) -> FoundMarfa {
        FoundMarfa(
            folder: folder, name: name, program: program, release: release, isFromHomebrew: isFromHomebrew(program),
            log: log)
    }
}

// What `marfa server install` wrote in `.env`, which `uninstall` keeps.
struct InstallSettings {
    let name: String?
    // No LaunchAgent need run a Docker install.
    let isDocker: Bool

    init?(in folder: URL) {
        let file = folder.appending(path: ".env", directoryHint: .notDirectory)
        guard exists(file) else { return nil }
        var values: [String: String] = [:]
        for line in ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline) {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            if values[key] == nil {
                values[key] = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
        }
        name = values["MARFA_NAME"].flatMap { $0.isEmpty ? nil : $0 }
        isDocker = values["MARFA_RUNTIME"] == "docker"
    }
}

extension LocalMarfa {
    // The install to show: the one given while it has a service, else the default folder's, else one that runs, else
    // the first.
    func look(_ stage: InstallFailure.Stage, showing: FoundMarfa? = nil, passingOver missing: [FoundMarfa] = [])
        async throws(InstallFailure) -> Status
    {
        if let showing, looks(in: showing.folder) {
            let place = place(showing.folder)
            if place.hasService, place.name == showing.name { return try await read(place, stage) }
        }
        let configured = place(configuration.serverFolder)
        var waiting: InstallFailure?
        switch configured.standing {
        case .installed: return try await read(configured, stage)
        case .agentAlone where !isPassedOver(configured, missing):
            waiting = .installMissing(configured.found(), stage: stage)
        case .agentAlone, .removed, .nothing: break
        }
        var standing: Status?
        for place in foldersElsewhere().map(place) where !isPassedOver(place, missing) {
            do throws(InstallFailure) {
                let status = try await read(place, stage)
                if status.isRunning { return status }
                if standing == nil { standing = status }
            } catch {
                if error.kind == .canceled { throw error }
                waiting = waiting ?? error
            }
        }
        if let standing { return standing }
        if let waiting { throw waiting }
        return configured.standing == .removed ? .removedKeepingData : .notInstalled
    }

    // `marfa server install` refuses a folder with kept data under any name but the one it had.
    var newName: String { InstallSettings(in: configuration.serverFolder)?.name ?? configuration.name }

    // One in the new install's folder under another name is not: its LaunchAgent would run the new install as well.
    private func isPassedOver(_ place: Place, _ missing: [FoundMarfa]) -> Bool {
        guard place.standing == .agentAlone, missing.contains(where: place.isRunAs) else { return false }
        return place.name == newName
            || !isSameFolder(place.folder.plainPath, configuration.serverFolder)
    }

    private func read(_ place: Place, _ stage: InstallFailure.Stage) async throws(InstallFailure) -> Status {
        if place.standing == .agentAlone { throw .installMissing(place.found(), stage: stage) }
        if place.isMissingProgram { throw .programsMissing(place.found(), stage: stage) }
        let ran = try await marfa(
            place, ["server", "status", "--json", "--dir", place.folder.plainPath], stage: stage,
            timeLimit: limits.command)
        let status: ServerStatus = try decode(ran, stage: stage, what: "marfa server status")
        return .installed(place.found(release: status.release), status)
    }

    // The install a call was given, once it is seen to be what is there: the same folder, LaunchAgent and program.
    func target(_ marfa: FoundMarfa, _ stage: InstallFailure.Stage) throws(InstallFailure) -> Place {
        guard looks(in: marfa.folder) else { throw .marfaChanged(marfa, stage: stage) }
        try refuseNameInUse(marfa.name, for: marfa.folder, stage)
        let target = place(marfa.folder)
        guard target.hasService, target.isRunAs(marfa) else { throw .marfaChanged(marfa, stage: stage) }
        if target.standing == .agentAlone { throw .installMissing(target.found(), stage: stage) }
        return target
    }

    // A removal that stopped once the service was gone can be finished.
    func removalTarget(_ marfa: FoundMarfa) throws(InstallFailure) -> Place {
        let removed = Place(marfa.folder, in: configuration, program: marfa.program)
        guard looks(in: marfa.folder), removed.standing == .removed, removed.name == marfa.name else {
            return try target(marfa, .removing)
        }
        try refuseNameInUse(marfa.name, for: marfa.folder, .removing)
        return removed
    }

    // `marfa server` takes the name from the folder's `.env`, and finds the service by that name whatever folder it runs.
    func refuseNameInUse(_ unsaid: String, for folder: URL, _ stage: InstallFailure.Stage) throws(InstallFailure) {
        let name = InstallSettings(in: folder)?.name ?? unsaid
        for place in [configuration.launchAgents, folder] {
            if let agent = ServerAgent.named(name, in: place), !isSameFolder(agent.folder, folder) {
                throw .nameInUse(agent, for: folder, stage: stage)
            }
        }
    }

    func place(_ folder: URL) -> Place { Place(folder, in: configuration, program: configuration.marfa) }

    // An app that sets a folder of its own, as a test or a Debug build does, is kept to that folder.
    private func looks(in folder: URL) -> Bool {
        configuration.usesDefaultFolder || isSameFolder(folder.plainPath, configuration.serverFolder)
    }

    // Folders other than the default that this person's native servers run from.
    private func foldersElsewhere() -> [URL] {
        guard configuration.usesDefaultFolder else { return [] }
        var folders: [URL] = []
        for agent in ServerAgent.all(in: configuration.launchAgents)?.read ?? [] where agent.isNative {
            let folder = URL(filePath: agent.folder, directoryHint: .isDirectory)
            guard !isSameFolder(agent.folder, configuration.serverFolder), belongsToThisPerson(folder),
                !folders.contains(where: { isSameFolder(agent.folder, $0) })
            else { continue }
            folders.append(folder)
        }
        return folders
    }
}

extension LocalMarfa.Status {
    var found: FoundMarfa? {
        if case .installed(let found, _) = self { found } else { nil }
    }

    fileprivate var isRunning: Bool {
        if case .installed(_, let status) = self { status.running } else { false }
    }
}

extension InstallFailure.Kind {
    /// The Marfa the failure is about, when it carries one.
    public var found: FoundMarfa? {
        switch self {
        case .alreadyInstalled(let found), .installMissing(let found), .programsMissing(let found),
            .ownedByHomebrew(let found, _):
            found
        default: nil
        }
    }
}

extension InstallFailure {
    static func alreadyInstalled(_ found: FoundMarfa) -> InstallFailure {
        let release = found.release.map { " \($0)" } ?? ""
        return InstallFailure(
            stage: .downloading, kind: .alreadyInstalled(found),
            reason: "Marfa\(release) is already on this Mac, in \(found.folder.plainPath), so nothing was installed.")
    }

    static func installMissing(_ found: FoundMarfa, stage: Stage) -> InstallFailure {
        InstallFailure(
            stage: stage, kind: .installMissing(found),
            reason: "\(ServerAgent.prefix)\(found.name) runs the Marfa in \(found.folder.plainPath), and there is no "
                + "install there. If it is on another disk, connect that disk.")
    }

    static func nameInUse(_ agent: ServerAgent, for folder: URL, stage: Stage) -> InstallFailure {
        InstallFailure(
            stage: stage, kind: .nameInUse(folder: URL(filePath: agent.folder, directoryHint: .isDirectory)),
            reason: "\(agent.label) runs the Marfa in \(agent.folder), so nothing was done with \(folder.plainPath), "
                + "which has the same name.")
    }

    static func marfaChanged(_ marfa: FoundMarfa, stage: Stage) -> InstallFailure {
        InstallFailure(
            stage: stage, kind: .marfaChanged,
            reason: "What runs the Marfa in \(marfa.folder.plainPath) is no longer "
                + "\(ServerAgent.prefix)\(marfa.name) with \(marfa.program.plainPath), so nothing was changed.")
    }

    static func programsMissing(_ found: FoundMarfa, stage: Stage) -> InstallFailure {
        InstallFailure(
            stage: stage, kind: .programsMissing(found),
            reason: "\(found.program.plainPath) is missing, and it runs the Marfa in \(found.folder.plainPath).")
    }

    static func ownedByHomebrew(_ found: FoundMarfa, stage: Stage, doing: String, command: String, note: String = "")
        -> InstallFailure
    {
        InstallFailure(
            stage: stage, kind: .ownedByHomebrew(found, command: command),
            reason: "Homebrew installed this Marfa's programs, so nothing was changed.\(note) To \(doing) it, run: "
                + command)
    }
}

func exists(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.plainPath) }

private func isSameFolder(_ path: String, _ folder: URL) -> Bool {
    let (path, other) = (URL(filePath: path, directoryHint: .isDirectory).plainPath, folder.plainPath)
    return (realPath(path) ?? path) == (realPath(other) ?? other)
}

// A folder that is gone is still this person's, and one this account cannot reach is not.
private func belongsToThisPerson(_ folder: URL) -> Bool {
    var found = stat()
    guard stat(folder.plainPath, &found) == 0 else { return errno == ENOENT || errno == ENOTDIR }
    return found.st_uid == getuid()
}

// As `native.rs`: Homebrew's programs are in `<prefix>/Cellar/<formula>/<version>/` once links are followed.
func isFromHomebrew(_ program: URL) -> Bool {
    guard let real = realPath(program.plainPath) else { return false }
    let parts = (real as NSString).pathComponents
    guard let cellar = parts.firstIndex(of: "Cellar") else { return false }
    return cellar > 0 && parts.count > cellar + 3
}

func shellQuoted(_ text: String) -> String {
    text.wholeMatch(of: /[A-Za-z0-9\/._+-]+/) != nil ? text : "'" + text.replacing("'", with: #"'\''"#) + "'"
}
#endif
