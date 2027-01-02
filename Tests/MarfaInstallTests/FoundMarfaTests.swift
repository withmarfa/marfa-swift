#if os(macOS)
import Foundation
import Testing

@testable import MarfaInstall

// A home folder with installs in it, each as `marfa server install` leaves it.
private struct Mac {
    let root: URL
    let runner: FakeRunner
    let fetcher = FakeFetcher()
    let configuration: InstallConfiguration

    // `running` names the folders whose server runs.
    init(running: [String] = [], refusing: [String] = []) throws {
        // The Mac's temporary folder is behind a link, which a program's real path does not show.
        root = URL(filePath: try #require(realPath(try temporaryRoot().path)), directoryHint: .isDirectory)
        configuration = InstallConfiguration(home: root.appending(path: "home", directoryHint: .isDirectory))
        runner = FakeRunner { run in
            guard run.arguments.contains("status") else { return .json(Self.answer(to: run)) }
            let folder = URL(filePath: run.arguments.last ?? "").lastPathComponent
            if refusing.contains(folder) { return .refused(#"{"error":{"code":"io","message":"broken"}}"#, exit: 1) }
            return .json(
                statusReport.replacingOccurrences(
                    of: #""running": true"#, with: #""running": \#(running.contains(folder))"#))
        }
    }

    // The Marfa in `folder`, as `status(showing:)` gave it.
    func found(_ folder: String, name: String, program: String) -> FoundMarfa {
        FoundMarfa(
            folder: root.appending(path: folder, directoryHint: .isDirectory), name: name,
            program: URL(filePath: program, directoryHint: .notDirectory), release: "0.0.137", isFromHomebrew: false,
            log: configuration.log(of: name))
    }

    private static func answer(to run: ProgramRun) -> String {
        if run.arguments.contains("install") { return installReport }
        if run.arguments.contains("setup") { return #"{"url":"http://localhost:8642/setup#handoff=abc"}"# }
        return #"{"name":"marfa","from":"0.0.136","release":"0.0.137","changed":true}"#
    }

    var local: LocalMarfa { LocalMarfa(configuration: configuration, runner: runner, fetcher: fetcher) }
    var agents: URL { launchAgents(root) }
    func path(_ path: String) -> String { root.appending(path: path).path }
    var ran: [String] { runner.runs.map { ([$0.executable.path] + $0.arguments).joined(separator: " ") } }

    @discardableResult
    func program(_ path: String) throws -> String {
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        return file.path
    }

    // Homebrew's `bin/marfa`, which links into the `Cellar` as its formula installs it.
    func homebrew() throws -> String {
        try program("brew/Cellar/marfa/0.0.137/libexec/marfa")
        let links = [
            ("brew/Cellar/marfa/0.0.137/bin/marfa", "../libexec/marfa"),
            ("brew/bin/marfa", "../Cellar/marfa/0.0.137/bin/marfa"),
        ]
        for (link, destination) in links {
            let file = root.appending(path: link)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: destination)
        }
        return path("brew/bin/marfa")
    }

    @discardableResult
    func install(_ folder: String, name: String, program: String, settings: Bool = true) throws -> String {
        if settings {
            let home = root.appending(path: folder)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try Data("MARFA_NAME=\(name)\nMARFA_RUNTIME=native\n".utf8).write(to: home.appending(path: ".env"))
        }
        try launchAgent(name: name, marfa: program, dir: path(folder), in: agents)
        return path(folder)
    }
}

private func kind(_ call: () async throws(InstallFailure) -> Void) async -> InstallFailure.Kind? {
    do {
        try await call()
        return nil
    } catch {
        return error.kind
    }
}

private typealias Action = @Sendable (LocalMarfa, FoundMarfa) async throws(InstallFailure) -> Void

// Every call that acts on a Marfa, by the word its command line has.
private let actions: [(word: String, call: Action)] = [
    ("start", { local, marfa async throws(InstallFailure) in try await local.start(marfa) }),
    ("stop", { local, marfa async throws(InstallFailure) in try await local.stop(marfa) }),
    ("restart", { local, marfa async throws(InstallFailure) in try await local.restart(marfa) }),
    ("setup", { local, marfa async throws(InstallFailure) in _ = try await local.setupLink(for: marfa) }),
    ("install.sh", { local, marfa async throws(InstallFailure) in try await local.installPrograms(for: marfa) }),
    ("upgrade", { local, marfa async throws(InstallFailure) in try await local.upgrade(marfa) }),
    ("uninstall", { local, marfa async throws(InstallFailure) in try await local.remove(marfa) }),
]

@Suite(.timeLimit(.minutes(1)))
struct FoundMarfaTests {
    @Test func aMarfaInAnotherFolderIsFoundAndEveryCallActsOnItWithItsOwnPrograms() async throws {
        let mac = try Mac(running: ["my marfa"])
        try mac.program("home/.local/bin/marfa-server")
        let own = try mac.program("tools/marfa")
        try mac.program("tools/marfa-server")
        try mac.program("tools/.marfa-server.ran.work")
        let folder = try mac.install("my marfa", name: "work", program: own)
        let local = mac.local
        guard case .installed(let found, _) = try await local.status() else {
            Issue.record("not found")
            return
        }
        #expect(found.folder.plainPath == folder && found.name == "work" && found.program.path == own)
        #expect(found.release == "0.0.137" && !found.isFromHomebrew)
        #expect(found.log.path == mac.path("home/Library/Logs/Marfa/work.log"))
        try await local.stop(found)
        try await local.start(found)
        _ = try await local.setupLink(for: found)
        try await local.installPrograms(for: found)
        try await local.upgrade(found)
        let removed = try await local.remove(found)
        #expect(removed.deleted.isEmpty && removed.kept.isEmpty && removed.keptFor.isEmpty)
        #expect(FileManager.default.fileExists(atPath: mac.path("tools/marfa-server")))
        #expect(FileManager.default.fileExists(atPath: mac.path("home/.local/bin/marfa-server")))
        #expect(
            mac.ran.filter { !$0.hasPrefix("/bin/sh") } == [
                "\(own) server status --json --dir \(folder)", "\(own) server stop --json --dir \(folder)",
                "\(own) server start --json --dir \(folder)",
                "\(own) --socket \(folder)/data/control/marfa.sock setup open --no-browser --json",
                "\(own) server upgrade --json --dir \(folder)",
                "\(own) server uninstall --yes --json --dir \(folder)",
            ])
        let script = try #require(mac.runner.runs.first { $0.executable.path == "/bin/sh" })
        #expect(script.environment["MARFA_INSTALL_DIR"] == mac.path("tools"))
    }

    @Test func homebrewsProgramsAreNamedAndLeftToHomebrew() async throws {
        let mac = try Mac()
        let own = try mac.homebrew()
        let folder = try mac.install("home/marfa-server", name: "marfa", program: own)
        let local = mac.local
        guard case .installed(let found, _) = try await local.status() else {
            Issue.record("not found")
            return
        }
        #expect(found.isFromHomebrew && found.program.path == own && found.folder.plainPath == folder)
        try await local.start(found)
        let ran = mac.ran
        #expect(ran.last == "\(own) server start --json --dir \(folder)")
        let unread = FoundMarfa(
            folder: found.folder, name: "marfa", program: found.program, release: nil, isFromHomebrew: true,
            log: found.log)
        let upgrade = InstallFailure.Kind.ownedByHomebrew(
            unread, command: "brew upgrade marfa && \(own) server upgrade --dir \(folder)")
        #expect(
            await kind { () async throws(InstallFailure) in try await local.installPrograms(for: found) } == upgrade)
        #expect(await kind { () async throws(InstallFailure) in try await local.upgrade(found) } == upgrade)
        #expect(
            await kind { () async throws(InstallFailure) in try await local.remove(found) }
                == .ownedByHomebrew(
                    unread, command: "\(own) server uninstall --dir \(folder) && brew uninstall marfa"))
        #expect(mac.ran == ran && mac.fetcher.requests.isEmpty)
    }

    // Two versions in the Cellar are one formula, which one `brew uninstall` removes.
    @Test(arguments: ["brew/bin/marfa", "brew/Cellar/marfa/0.0.136/libexec/marfa", "tools/marfa"])
    func theHomebrewRemovalLeavesTheProgramsThatAnotherMarfaRunsFrom(other: String) async throws {
        let mac = try Mac()
        let own = try mac.homebrew()
        let folder = try mac.install("home/marfa-server", name: "marfa", program: own)
        if !exists(mac.root.appending(path: other)) { try mac.program(other) }
        try mac.install("work", name: "work", program: mac.path(other))
        let found = try #require(try await mac.local.status().found)
        do throws(InstallFailure) {
            try await mac.local.remove(found)
            Issue.record("removed")
        } catch {
            guard case .ownedByHomebrew(_, let command) = error.kind else {
                Issue.record("\(error.kind)")
                return
            }
            let isShared = other != "tools/marfa"
            #expect(
                command == "\(own) server uninstall --dir \(folder)" + (isShared ? "" : " && brew uninstall marfa"))
            #expect(error.reason.contains("so.marfa.server.work") == isShared)
            #expect(error.reason.contains("also removes the `marfa` command line") == !isShared)
            #expect(error.reason.hasSuffix("run: \(command)"))
        }
    }

    @Test(arguments: ["home/marfa-server", "elsewhere"])
    func installingBesideAMarfaChangesNothingAndNamesIt(folder: String) async throws {
        let mac = try Mac()
        try mac.install(folder, name: "marfa", program: try mac.program("tools/marfa"))
        let refused = await kind { () async throws(InstallFailure) in _ = try await mac.local.install() }
        guard case .alreadyInstalled(let found)? = refused else {
            Issue.record("\(String(describing: refused))")
            return
        }
        #expect(found.folder.plainPath == mac.path(folder) && found.release == "0.0.137")
        #expect(mac.runner.runs.allSatisfy { $0.arguments.contains("status") } && mac.fetcher.requests.isEmpty)
        // The witness: with its LaunchAgent gone, the same call installs.
        try FileManager.default.removeItem(at: mac.agents)
        _ = try await mac.local.install()
        #expect(mac.runner.runs.last?.executable.path == mac.path("home/.local/bin/marfa"))
    }

    @Test func theDefaultFolderComesFirstThenTheOneThatRuns() async throws {
        let mac = try Mac(running: ["b"])
        let own = try mac.program("tools/marfa")
        for name in ["a", "b", "c"] { try mac.install(name, name: name, program: own) }
        #expect(try await mac.local.status().found?.name == "b")
        try mac.install("home/marfa-server", name: "marfa", program: own)
        #expect(try await mac.local.status().found?.name == "marfa")
    }

    @Test func everyCallActsOnTheMarfaItIsGivenWhicheverStatusGives() async throws {
        let mac = try Mac(running: ["trial"])
        let (own, other) = (try mac.program("real/marfa"), try mac.program("tools/marfa"))
        try mac.install("work", name: "work", program: own)
        let local = mac.local
        let work = try #require(try await local.status().found)
        try mac.install("trial", name: "trial", program: other)
        for (word, call) in actions {
            #expect(try await local.status().found?.name == "trial")
            try await call(local, work)
            let run = try #require(mac.runner.runs.last)
            if word == "install.sh" {
                #expect(run.environment["MARFA_INSTALL_DIR"] == mac.path("real"))
            } else {
                #expect(run.executable.path == own && run.arguments.contains(word))
                #expect(run.arguments.contains { $0.hasPrefix(mac.path("work")) })
            }
        }
    }

    @Test func aStatusThatFailsMovesNoCallToAnotherMarfa() async throws {
        let mac = try Mac(running: ["b"], refusing: ["a"])
        let own = try mac.program("tools/marfa")
        let folder = try mac.install("a", name: "a", program: own)
        try mac.install("b", name: "b", program: own)
        let local = mac.local
        let shown = mac.found("a", name: "a", program: own)
        #expect(
            await kind { () async throws(InstallFailure) in _ = try await local.status(showing: shown) } == .refused)
        try await local.start(shown)
        #expect(mac.ran.last == "\(own) server start --json --dir \(folder)")
    }

    @Test(arguments: ["program", "name", "gone", "another app's"])
    func noCallActsOnAMarfaThatIsNotTheOneShown(change: String) async throws {
        let mac = try Mac()
        let own = try mac.program("home/.local/bin/marfa")
        try mac.program("home/.local/bin/marfa-server")
        try mac.install("home/marfa-server", name: "marfa", program: own)
        try mac.install("work", name: "work", program: own)
        var local = mac.local
        let shown = mac.found("work", name: "work", program: own)
        switch change {
        case "program": try mac.install("work", name: "work", program: try mac.program("tools/marfa"))
        case "name":
            try FileManager.default.removeItem(at: mac.agents.appending(path: "so.marfa.server.work.plist"))
            try mac.install("work", name: "other", program: own)
        case "gone":
            try FileManager.default.removeItem(at: mac.agents.appending(path: "so.marfa.server.work.plist"))
            try FileManager.default.removeItem(at: mac.root.appending(path: "work"))
        default:
            var configuration = mac.configuration
            configuration.serverFolder = mac.root.appending(path: "debug", directoryHint: .isDirectory)
            local = LocalMarfa(configuration: configuration, runner: mac.runner, fetcher: mac.fetcher)
        }
        for (word, call) in actions {
            let refused = await kind { () async throws(InstallFailure) in try await call(local, shown) }
            #expect(refused == .marfaChanged, "\(word)")
        }
        #expect(mac.runner.runs.isEmpty && mac.fetcher.requests.isEmpty)
        #expect(FileManager.default.fileExists(atPath: mac.path("home/.local/bin/marfa-server")))
    }

    @Test func aMarfaThatChangesDuringTheDownloadGetsNoPrograms() async throws {
        let mac = try Mac()
        let (own, other) = (try mac.program("tools/marfa"), try mac.program("other/marfa"))
        try mac.install("work", name: "work", program: own)
        let release = FakeRelease()
        let fetcher = FakeFetcher { address in
            try? launchAgent(name: "work", marfa: other, dir: mac.path("work"), in: mac.agents)
            return release.answer(address)
        }
        let local = LocalMarfa(configuration: mac.configuration, runner: mac.runner, fetcher: fetcher)
        let shown = mac.found("work", name: "work", program: own)
        #expect(
            await kind { () async throws(InstallFailure) in try await local.installPrograms(for: shown) }
                == .marfaChanged)
        #expect(mac.runner.runs.isEmpty && !fetcher.requests.isEmpty)
    }

    @Test func statusKeepsToTheMarfaShownWhileItIsThere() async throws {
        let mac = try Mac(running: ["b"])
        let own = try mac.program("tools/marfa")
        for name in ["a", "b"] { try mac.install(name, name: name, program: own) }
        try mac.install("home/marfa-server", name: "marfa", program: own)
        let shown = mac.found("a", name: "a", program: own)
        #expect(try await mac.local.status(showing: shown).found?.name == "a")
        try FileManager.default.removeItem(at: mac.root.appending(path: "a"))
        let missing = await kind { () async throws(InstallFailure) in
            _ = try await mac.local.status(showing: shown)
        }
        guard case .installMissing(let found)? = missing else {
            Issue.record("\(String(describing: missing))")
            return
        }
        #expect(found.name == "a")
        try FileManager.default.removeItem(at: mac.agents.appending(path: "so.marfa.server.a.plist"))
        #expect(try await mac.local.status(showing: shown).found?.name == "marfa")
    }

    @Test func aFolderThatIsGoneIsSaidToBeAndStopsAnInstallBeforeAnythingIsFetched() async throws {
        let mac = try Mac()
        let own = try mac.program("tools/marfa")
        try mac.install("unplugged", name: "marfa", program: own, settings: false)
        let missing = mac.found("unplugged", name: "marfa", program: own)
        let calls: [(LocalMarfa) async throws(InstallFailure) -> Void] = [
            { local async throws(InstallFailure) in _ = try await local.status() },
            { local async throws(InstallFailure) in _ = try await local.install() },
            { local async throws(InstallFailure) in try await local.start(missing) },
            { local async throws(InstallFailure) in try await local.installPrograms(for: missing) },
        ]
        for call in calls {
            let refused = await kind { () async throws(InstallFailure) in try await call(mac.local) }
            guard case .installMissing(let found)? = refused else {
                Issue.record("\(String(describing: refused))")
                continue
            }
            #expect(found.name == "marfa" && found.folder.plainPath == mac.path("unplugged"))
        }
        #expect(mac.runner.runs.isEmpty && mac.fetcher.requests.isEmpty)
        try mac.install("whole", name: "whole", program: own)
        #expect(try await mac.local.status().found?.name == "whole")
    }

    @Test func anInstallPassesOverTheMissingMarfasThePersonWasShownAndNoOther() async throws {
        let mac = try Mac()
        let own = try mac.program("tools/marfa")
        for name in ["trial", "older"] { try mac.install(name, name: name, program: own, settings: false) }
        let trial = mac.found("trial", name: "trial", program: own)
        let older = mac.found("older", name: "older", program: own)
        let install: (_ over: [FoundMarfa]) async -> InstallFailure.Kind? = { over in
            await kind { () async throws(InstallFailure) in _ = try await mac.local.install(passingOver: over) }
        }
        #expect(await install([trial])?.found?.name == "older")
        #expect(await install([older])?.found?.name == "trial")
        #expect(await install([trial, mac.found("older", name: "older", program: "/x/marfa")])?.found?.name == "older")
        #expect(mac.runner.runs.isEmpty && mac.fetcher.requests.isEmpty)
        #expect(await install([trial, older]) == nil)
        #expect(mac.ran.last?.contains("server install ") == true)

        // The disk is back.
        try mac.install("trial", name: "trial", program: own)
        guard case .alreadyInstalled(let found)? = await install([trial, older]) else {
            Issue.record("installed beside a Marfa that is there")
            return
        }
        #expect(found.name == "trial")
    }

    @Test func aMissingMarfaOfTheSameNameInTheSameFolderIsLeftToTheCommandLineToRefuse() async throws {
        let mac = try Mac()
        let own = mac.path("gone/marfa")
        try mac.install("home/marfa-server", name: "marfa", program: own, settings: false)
        let said = "the launchd agent so.marfa.server.marfa already exists, and no install in /x made it"
        let runner = FakeRunner { run in
            run.executable.path == "/bin/sh"
                ? Scripted() : .refused(#"{"error":{"code":"usage","message":"\#(said)"},"exit":2}"#, exit: 2)
        }
        let local = LocalMarfa(configuration: mac.configuration, runner: runner, fetcher: mac.fetcher)
        do throws(InstallFailure) {
            _ = try await local.install(passingOver: [mac.found("home/marfa-server", name: "marfa", program: own)])
            Issue.record("installed")
        } catch {
            #expect(error.kind == .refused && error.stage == .starting && error.reason == said)
            #expect(runner.runs.last?.executable.path == mac.path("home/.local/bin/marfa"))
        }
    }

    @Test func aMissingMarfaOfTheSameNameInAnotherFolderStopsAnInstallBeforeAnythingIsFetched() async throws {
        let mac = try Mac()
        let own = mac.path("gone/marfa")
        try mac.install("trial", name: "marfa", program: own, settings: false)
        let trial = mac.found("trial", name: "marfa", program: own)
        let refused = await kind { () async throws(InstallFailure) in
            _ = try await mac.local.install(passingOver: [trial])
        }
        #expect(refused == .nameInUse(folder: trial.folder))
        #expect(mac.runner.runs.isEmpty && mac.fetcher.requests.isEmpty)
    }

    // Its LaunchAgent would run the new install too, beside the new one's own.
    @Test func aMissingMarfaOfAnotherNameInTheNewOnesFolderIsNotPassedOver() async throws {
        let mac = try Mac()
        let own = try mac.program("tools/marfa")
        try mac.install("home/marfa-server", name: "trial", program: own, settings: false)
        let trial = mac.found("home/marfa-server", name: "trial", program: own)
        let refused = await kind { () async throws(InstallFailure) in
            _ = try await mac.local.install(passingOver: [trial])
        }
        #expect(refused?.found?.name == "trial" && mac.runner.runs.isEmpty)
    }

    @Test func aProgramThatIsGoneIsSaidToBeAndAnUpgradeGivesTheInstallOthers() async throws {
        let mac = try Mac()
        let folder = try mac.install("elsewhere", name: "work", program: mac.path("gone/marfa"))
        let local = mac.local
        let found = mac.found("elsewhere", name: "work", program: mac.path("gone/marfa"))
        for refused in [
            await kind { () async throws(InstallFailure) in _ = try await local.status() },
            await kind { () async throws(InstallFailure) in _ = try await local.install() },
            await kind { () async throws(InstallFailure) in try await local.start(found) },
            await kind { () async throws(InstallFailure) in try await local.upgrade(found) },
        ] {
            guard case .programsMissing(let found)? = refused else {
                Issue.record("\(String(describing: refused))")
                continue
            }
            #expect(found.program.path == mac.path("gone/marfa") && found.release == nil)
        }
        #expect(mac.runner.runs.isEmpty && mac.fetcher.requests.isEmpty)
        try await local.installPrograms(for: found)
        #expect(mac.runner.runs.last?.environment["MARFA_INSTALL_DIR"] == mac.path("home/.local/bin"))
        let given = try mac.program("home/.local/bin/marfa")
        try await local.upgrade(found)
        #expect(mac.ran.last == "\(given) server upgrade --json --dir \(folder)")
    }

    @Test func installingInTheFolderThatARemovalKeptGoesOnWithTheSameMarfa() async throws {
        let mac = try Mac()
        let folder = try mac.install("work", name: "work", program: try mac.program("tools/marfa"))
        let found = try #require(try await mac.local.status().found)
        let removed = try await mac.local.remove(found)
        #expect(removed.keptFolder.plainPath == folder)
        try FileManager.default.removeItem(at: mac.agents)
        var configuration = mac.configuration
        configuration.serverFolder = removed.keptFolder
        let again = LocalMarfa(configuration: configuration, runner: mac.runner, fetcher: mac.fetcher)
        #expect(try await again.status() == .removedKeepingData)
        _ = try await again.install()
        // `marfa server install` refuses a kept folder under any name but its own.
        #expect(mac.ran.last?.contains(" --dir \(folder) --name work") == true)
    }

    @Test(arguments: [("work", "home/marfa-server"), ("home/marfa-server", "work")])
    func keptDataIsLeftAloneWhileAMarfaInAnotherFolderHasItsName(kept: String, live: String) async throws {
        let mac = try Mac()
        let own = try mac.program("home/.local/bin/marfa")
        let server = try mac.program("home/.local/bin/marfa-server")
        for folder in [kept, live] { try mac.install(folder, name: "marfa", program: own) }
        let (shown, running) = (
            mac.found(kept, name: "marfa", program: own), mac.found(live, name: "marfa", program: own)
        )
        var configuration = mac.configuration
        configuration.serverFolder = shown.folder
        let local = LocalMarfa(configuration: configuration, runner: mac.runner, fetcher: mac.fetcher)
        let install = { () async throws(InstallFailure) in _ = try await local.install() }

        // With the default folder set, the other one is found too.
        if kept == "work" {
            #expect(try await local.status(showing: shown) == .removedKeepingData)
            #expect(await kind(install) == .nameInUse(folder: running.folder))
        } else {
            #expect(try await local.status(showing: shown).found == running)
            #expect(await kind(install) == .alreadyInstalled(running))
        }
        for (word, call) in actions {
            let refused = await kind { () async throws(InstallFailure) in try await call(local, shown) }
            #expect(refused == .nameInUse(folder: running.folder), "\(word)")
        }
        #expect(mac.runner.runs.allSatisfy { $0.arguments.contains("status") } && mac.fetcher.requests.isEmpty)
        #expect(exists(URL(filePath: server)))

        // The witness: with the other's LaunchAgent gone, the same calls go ahead.
        try FileManager.default.removeItem(at: mac.agents)
        try await local.remove(shown)
        #expect(mac.ran.last == "\(own) server uninstall --yes --json --dir \(mac.path(kept))")
        try await install()
        #expect(mac.ran.last?.contains(" --dir \(mac.path(kept)) --name marfa") == true)
    }

    // The command line goes by the name in `.env`, for a Docker install's LaunchAgent too.
    @Test(arguments: ["native", "docker"])
    func noCallActsOnAMarfaWhoseSettingsNameAnotherFoldersService(runtime: String) async throws {
        let mac = try Mac()
        let own = try mac.program("home/.local/bin/marfa")
        try mac.install("work", name: "work", program: own)
        try mac.install("home/marfa-server", name: "marfa", program: own)
        try Data("MARFA_NAME=marfa\nMARFA_RUNTIME=\(runtime)\n".utf8)
            .write(to: mac.root.appending(path: "work/.env"))
        let live = mac.configuration.serverFolder
        for (word, call) in actions {
            let refused = await kind { () async throws(InstallFailure) in
                try await call(mac.local, mac.found("work", name: "work", program: own))
            }
            #expect(refused == .nameInUse(folder: live), "\(word)")
        }
        #expect(mac.runner.runs.isEmpty && mac.fetcher.requests.isEmpty)
    }

    @Test func aNameThatIsTakenDuringTheDownloadIsNotUsed() async throws {
        let mac = try Mac()
        let release = FakeRelease()
        let fetcher = FakeFetcher { address in
            try? launchAgent(name: "marfa", marfa: "/x/marfa", dir: mac.path("work"), in: mac.agents)
            return release.answer(address)
        }
        let local = LocalMarfa(configuration: mac.configuration, runner: mac.runner, fetcher: fetcher)
        #expect(
            await kind { () async throws(InstallFailure) in _ = try await local.install() }
                == .nameInUse(folder: mac.root.appending(path: "work", directoryHint: .isDirectory)))
        #expect(mac.runner.runs.map(\.executable.path) == ["/bin/sh"])
    }

    @Test func removingAMarfaWhoseProgramsHomebrewRemovedLeavesHomebrewsFolderAlone() async throws {
        let mac = try Mac()
        let own = try mac.homebrew()
        let cloudflared = try mac.program("brew/bin/cloudflared")
        try mac.program("home/.local/bin/marfa")
        let server = try mac.program("home/.local/bin/marfa-server")
        try mac.install("home/marfa-server", name: "marfa", program: own)
        try FileManager.default.removeItem(at: mac.root.appending(path: "brew/bin/marfa"))
        try FileManager.default.removeItem(at: mac.root.appending(path: "brew/Cellar"))
        let gone = await kind { () async throws(InstallFailure) in _ = try await mac.local.status() }
        guard case .programsMissing(let found)? = gone else {
            Issue.record("\(String(describing: gone))")
            return
        }
        let removed = try await mac.local.remove(found)
        #expect(mac.ran.last?.contains("/home/.local/bin/marfa server uninstall ") == true)
        #expect(removed.deleted.isEmpty)
        #expect([cloudflared, server].allSatisfy { FileManager.default.fileExists(atPath: $0) })
    }

    @Test func removingAMarfaThatALinkStartsLeavesTheProgramsTheLinkNames() async throws {
        let mac = try Mac()
        let real = try mac.program("build/marfa")
        let server = try mac.program("build/marfa-server")
        let link = mac.path("home/.local/bin/marfa")
        try mac.program("home/.local/bin/other")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)
        try mac.install("home/marfa-server", name: "marfa", program: link)
        let found = try #require(try await mac.local.status().found)
        #expect(try await mac.local.remove(found).deleted.isEmpty)
        #expect(FileManager.default.fileExists(atPath: server))
    }

    @Test func aBrokenMarfaHidesNoOtherAndIsSaidWhenItIsTheOnlyOne() async throws {
        let mac = try Mac(refusing: ["a"])
        let own = try mac.program("tools/marfa")
        try mac.install("a", name: "a", program: own)
        #expect(await kind { () async throws(InstallFailure) in _ = try await mac.local.status() } == .refused)
        try mac.install("b", name: "b", program: own)
        #expect(try await mac.local.status().found?.name == "b")
    }

    @Test func anothersFolderAndADockerInstallAreNotThisPersonsMarfa() async throws {
        let mac = try Mac(running: ["elsewhere"])
        let own = try mac.program("tools/marfa")
        try launchAgent(name: "theirs", marfa: own, dir: "/usr/share", in: mac.agents)
        try mac.install("elsewhere", name: "docker", program: own)
        let file = mac.agents.appending(path: "so.marfa.server.docker.plist")
        let native = try String(contentsOf: file, encoding: .utf8)
        try Data(native.replacingOccurrences(of: "<string>run<", with: "<string>start<").utf8).write(to: file)
        #expect(try await mac.local.status() == .notInstalled)
        // The witness: the same LaunchAgent for a native server is found.
        try Data(native.utf8).write(to: file)
        #expect(try await mac.local.status().found?.name == "docker")
    }

    @Test func anAppThatSetsAFolderSeesThatFolderAlone() async throws {
        let mac = try Mac(running: ["persons"])
        try mac.install("persons", name: "marfa", program: try mac.program("tools/marfa"))
        var configuration = mac.configuration
        configuration.serverFolder = mac.root.appending(path: "debug", directoryHint: .isDirectory)
        let debug = LocalMarfa(configuration: configuration, runner: mac.runner, fetcher: mac.fetcher)
        #expect(try await debug.status() == .notInstalled)
        #expect(try await mac.local.status().found?.name == "marfa")
    }
}
#endif
