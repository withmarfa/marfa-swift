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
        try await local.stop()
        try await local.start()
        _ = try await local.setupLink()
        try await local.installPrograms()
        try await local.upgrade()
        let removed = try await local.remove()
        #expect(removed.deleted == ["marfa-server", ".marfa-server.ran.work"])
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
        try await local.start()
        let ran = mac.ran
        #expect(ran.last == "\(own) server start --json --dir \(folder)")
        let unread = FoundMarfa(
            folder: found.folder, name: "marfa", program: found.program, release: nil, isFromHomebrew: true,
            log: found.log)
        let upgrade = InstallFailure.Kind.ownedByHomebrew(
            unread, command: "brew upgrade marfa && \(own) server upgrade --dir \(folder)")
        #expect(await kind { () async throws(InstallFailure) in try await local.installPrograms() } == upgrade)
        #expect(await kind { () async throws(InstallFailure) in try await local.upgrade() } == upgrade)
        #expect(
            await kind { () async throws(InstallFailure) in try await local.remove() }
                == .ownedByHomebrew(
                    unread, command: "\(own) server uninstall --dir \(folder) && brew uninstall marfa"))
        #expect(mac.ran == ran && mac.fetcher.requests.isEmpty)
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
        try await mac.local.stop()
        #expect(mac.ran.last == "\(own) server stop --json --dir \(mac.path("b"))")
        try mac.install("home/marfa-server", name: "marfa", program: own)
        #expect(try await mac.local.status().found?.name == "marfa")
    }

    @Test func aCallActsOnTheMarfaLastShownAfterAnotherStarts() async throws {
        let mac = try Mac()
        let own = try mac.program("tools/marfa")
        try mac.install("b", name: "b", program: own)
        let local = mac.local
        #expect(try await local.status().found?.name == "b")
        try mac.install("a", name: "a", program: own)
        try mac.install("home/marfa-server", name: "marfa", program: own)
        try await local.start()
        #expect(mac.ran.last == "\(own) server start --json --dir \(mac.path("b"))")
        try FileManager.default.removeItem(at: mac.root.appending(path: "home/marfa-server/.env"))
        try FileManager.default.removeItem(at: mac.agents.appending(path: "so.marfa.server.marfa.plist"))
        #expect(try await local.status().found?.name == "b")
    }

    @Test func aFolderThatIsGoneIsSaidToBeAndStopsAnInstallBeforeAnythingIsFetched() async throws {
        let mac = try Mac()
        let own = try mac.program("tools/marfa")
        try mac.install("unplugged", name: "marfa", program: own, settings: false)
        let calls: [(LocalMarfa) async throws(InstallFailure) -> Void] = [
            { local async throws(InstallFailure) in _ = try await local.status() },
            { local async throws(InstallFailure) in _ = try await local.install() },
            { local async throws(InstallFailure) in try await local.start() },
            { local async throws(InstallFailure) in try await local.installPrograms() },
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

    @Test func aProgramThatIsGoneIsSaidToBeAndAnUpgradeGivesTheInstallOthers() async throws {
        let mac = try Mac()
        let folder = try mac.install("elsewhere", name: "work", program: mac.path("gone/marfa"))
        let local = mac.local
        for refused in [
            await kind { () async throws(InstallFailure) in _ = try await local.status() },
            await kind { () async throws(InstallFailure) in _ = try await local.install() },
            await kind { () async throws(InstallFailure) in try await local.start() },
            await kind { () async throws(InstallFailure) in try await local.upgrade() },
        ] {
            guard case .programsMissing(let found)? = refused else {
                Issue.record("\(String(describing: refused))")
                continue
            }
            #expect(found.program.path == mac.path("gone/marfa") && found.release == nil)
        }
        #expect(mac.runner.runs.isEmpty && mac.fetcher.requests.isEmpty)
        try await local.installPrograms()
        #expect(mac.runner.runs.last?.environment["MARFA_INSTALL_DIR"] == mac.path("home/.local/bin"))
        let given = try mac.program("home/.local/bin/marfa")
        try await local.upgrade()
        #expect(mac.ran.last == "\(given) server upgrade --json --dir \(folder)")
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
        try await debug.stop()
        #expect(mac.ran.last?.hasSuffix(" server stop --json --dir \(mac.path("debug"))") == true)
        #expect(try await mac.local.status().found?.name == "marfa")
    }
}
#endif
