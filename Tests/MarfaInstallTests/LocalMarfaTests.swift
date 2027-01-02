#if os(macOS)
import Foundation
import Testing

@testable import MarfaInstall

private let envelope =
    #"{"error":{"code":"install","message":"the server did not become healthy in 120 seconds (no answer yet). Its log ends:\nmarfa-server: listening","server":null,"local":null,"retry_after_seconds":null},"exit":3}"#

private func installing(
    script: Scripted = Scripted(lines: [
        "Downloading marfa 0.0.137 for darwin arm64...",
        "Warning: could not check who made this release, because this machine has neither the GitHub CLI (2.68 or later, signed in) nor a recent cosign.",
        "Installed marfa 0.0.137 and marfa-server 0.0.137 to /tmp/bin.",
    ]),
    server: Scripted = .json(installReport)
) -> FakeRunner {
    FakeRunner { run in run.executable.path == "/bin/sh" ? script : server }
}

@Suite(.timeLimit(.minutes(1)))
struct LocalMarfaInstallTests {
    @Test func installsWithTheScriptThenSetsUpTheServerByTheProgramsPathAndReadsTheReport() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = configuration(root)
        settings.name = "marfa-test"
        settings.port = 8642
        settings.autostart = false
        settings.release = "0.0.137"
        let scriptSeen = Recorded<String>()
        let runner = FakeRunner { run in
            guard run.executable.path == "/bin/sh" else { return .json(installReport) }
            var script = Scripted(lines: [
                "Downloading marfa 0.0.137 for darwin arm64...",
                "Checking who made this release with cosign...",
                "Installed marfa 0.0.137 and marfa-server 0.0.137 to /tmp/bin.",
            ])
            script.during = { run in
                let path = run.arguments[0]
                let attributes = try? FileManager.default.attributesOfItem(atPath: path)
                scriptSeen.add((try? String(contentsOfFile: path, encoding: .utf8)) ?? "missing")
                scriptSeen.add(String((attributes?[.posixPermissions] as? Int) ?? 0, radix: 8))
            }
            return script
        }
        var release = FakeRelease()
        release.script = Data("#!/bin/sh\necho hi\n".utf8)
        let fetcher = FakeFetcher(release)
        let checker = FakeChecker(release)
        let progress = Recorded<LocalMarfa.Progress>()
        let report = try await LocalMarfa(configuration: settings, runner: runner, fetcher: fetcher, checker: checker)
            .install { progress.add($0) }

        let files = "https://github.com/withmarfa/marfa/releases/download/v0.0.137/"
        #expect(
            fetcher.requests.map { "\($0.address.absoluteString) \($0.limit ?? 0)" } == [
                files + "marfa-0.0.137-checksums.txt 65536", files + "marfa-0.0.137-install.sh 1048576",
                files + "marfa-0.0.137-checksums.txt.sigstore.json 4194304",
            ])
        #expect(
            checker.checks == [
                FakeChecker.Check(
                    repository: .marfa, release: "0.0.137", bundle: release.proof, file: release.checksumsDigest)
            ])
        #expect(
            progress.all == [
                .downloading(release: nil), .downloading(release: "0.0.137"), .installing(release: "0.0.137"),
                .starting,
            ])
        let runs = runner.runs
        #expect(runs.count == 2)
        let script = runs[0]
        #expect(script.executable.path == "/bin/sh" && script.arguments.count == 1)
        #expect(scriptSeen.all == ["#!/bin/sh\necho hi\n", "600"])
        #expect(!FileManager.default.fileExists(atPath: script.arguments[0]), "the script's private folder is gone")
        #expect(
            script.environment == [
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
                "HOME": root.appending(path: "home").path, "MARFA_INSTALL_DIR": root.appending(path: "bin").path,
                "MARFA_VERSION": "0.0.137", "MARFA_CHECKSUMS_SHA256": release.checksumsDigest.sha256,
            ])
        let server = runs[1]
        #expect(server.executable.path == root.appending(path: "bin/marfa").path)
        #expect(
            server.arguments == [
                "server", "install", "--access", "local", "--json", "--yes", "--dir",
                root.appending(path: "marfa-server").path,
                "--name", "marfa-test", "--port", "8642", "--no-autostart",
            ])
        #expect(
            server.environment == [
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": root.appending(path: "home").path,
                "MARFA_NO_KEYCHAIN": "1",
            ])

        #expect(report.claimed == false && report.release == "0.0.137" && report.name == "marfa-test")
        #expect(report.address == URL(string: "http://localhost:8642") && report.port == 8642)
        #expect(report.localAddress == URL(string: "http://localhost:8642") && report.access == "local")
        #expect(report.setupURL?.absoluteString.hasPrefix("http://localhost:8642/setup#handoff=4f1c") == true)
        #expect(abs((report.setupExpiresAt?.timeIntervalSince1970 ?? 0) - 1_796_724_300.123) < 0.001)
        #expect(report.keepSettingsFile && report.changed && !report.autostart && report.autostartError == nil)
        #expect(
            report.backups
                == Backups(
                    status: "off", reason: "no_backup_destination",
                    say: "No backups are kept: this server has nowhere to put them."))
        #expect(report.host == "studio" && report.settings == "managed" && report.signInAddressLeft == nil)
        #expect(report.dir == "/tmp/mi/marfa-server" && report.runtime == "native")
    }

    @Test func theDefaultsLeaveThePortAndAutostartToTheCommandLine() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = installing()
        _ = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher()).install()
        let arguments = runner.runs[1].arguments
        #expect(!arguments.contains("--port") && !arguments.contains("--no-autostart"))
        #expect(arguments.contains("--name") && arguments[arguments.firstIndex(of: "--name")! + 1] == "marfa")
    }

    @Test func theScriptsWarningsReachTheCaller() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = installing(
            script: Scripted(
                lines: [
                    "Downloading marfa 0.0.137 for darwin arm64...",
                    "Warning: could not check who made this release, because this machine has neither the GitHub CLI (2.68 or later, signed in) nor a recent cosign.",
                    "The archive matches the release's checksum file, which shows it is whole but not who made it.",
                    "Installed marfa 0.0.137 and marfa-server 0.0.137 to /tmp/bin.",
                ], errors: ["Warning: /tmp/bin is not on your PATH."]))
        let progress = Recorded<LocalMarfa.Progress>()
        _ = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher()).install {
            progress.add($0)
        }
        #expect(
            progress.all == [
                .downloading(release: nil), .downloading(release: "0.0.137"), .installing(release: "0.0.137"),
                .warning(
                    "could not check who made this release, because this machine has neither the GitHub CLI (2.68 or later, signed in) nor a recent cosign."
                ),
                .warning("/tmp/bin is not on your PATH."), .starting,
            ])
    }

    @Test func installingTheProgramsAloneLeavesTheServerAlone() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = installing()
        let progress = Recorded<LocalMarfa.Progress>()
        try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
            .installPrograms(for: try shown(root)) { progress.add($0) }
        #expect(runner.runs.map(\.executable.path) == ["/bin/sh"])
        #expect(progress.all.contains(.installing(release: "0.0.137")) && !progress.all.contains(.starting))
    }

    @Test func aClaimedInstallReportsNoSetupLink() async throws {
        let claimed =
            installReport
            .replacingOccurrences(of: #""claimed": false"#, with: #""claimed": true"#)
            .replacing(#/"setup_url": "[^"]*"/#, with: #""setup_url": null"#)
            .replacing(#/"setup_expires_at": "[^"]*"/#, with: #""setup_expires_at": null"#)
        let report = try await LocalMarfa(
            configuration: configuration(try temporaryRoot()), runner: installing(server: .json(claimed)),
            fetcher: FakeFetcher()
        ).install()
        #expect(report.claimed && report.setupURL == nil && report.setupExpiresAt == nil)
    }

    @Test func aReportWithFieldsAddedLaterStillReads() throws {
        let later = installReport.replacingOccurrences(
            of: #""installed": true,"#, with: #""installed": true, "new": [1],"#)
        let report = try JSONDecoder().decode(InstallReport.self, from: Data(later.utf8))
        #expect(report.port == 8642)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct LocalMarfaInstallFailureTests {
    private func failure(
        runner: FakeRunner, fetcher: FakeFetcher = FakeFetcher(), progress: Recorded<LocalMarfa.Progress> = .init()
    ) async throws -> InstallFailure {
        let local = LocalMarfa(configuration: configuration(try temporaryRoot()), runner: runner, fetcher: fetcher)
        do throws(InstallFailure) {
            _ = try await local.install { progress.add($0) }
        } catch {
            return error
        }
        Issue.record("the install did not fail")
        return InstallFailure(stage: .status, kind: .refused, reason: "")
    }

    @Test func aScriptThatCannotBeDownloadedEndsAtDownloadingAndRunsNothing() async throws {
        let runner = installing()
        let failed = try await failure(
            runner: runner,
            fetcher: FakeFetcher { _ in .failure(.offline) })
        #expect(failed.stage == .downloading && failed.kind == .network && failed.reason == "offline")
        #expect(runner.runs.isEmpty)
    }

    @Test func aPageInPlaceOfTheScriptIsNeverRun() async throws {
        let runner = installing()
        var release = FakeRelease()
        release.script = Data("<html>Sign in to the Wi-Fi</html>".utf8)
        let failed = try await failure(runner: runner, fetcher: FakeFetcher(release))
        #expect(failed.stage == .downloading && failed.kind == .network)
        #expect(runner.runs.isEmpty)
    }

    @Test func aScriptFailureGivesItsLastRefusalLineAndTheStageItReached() async throws {
        let refused = Scripted(
            lines: ["Downloading marfa 0.0.137 for darwin arm64..."],
            errors: [
                "curl: (22) The requested URL returned error: 404",
                "marfa install: could not download marfa-0.0.137-darwin-arm64.tar.gz from https://github.com. Check that release 0.0.137 exists and carries it.",
            ], end: .exited(1))
        let failed = try await failure(runner: installing(script: refused))
        #expect(failed.stage == .downloading && failed.kind == .refused && failed.exitStatus == 1)
        #expect(failed.reason.hasPrefix("could not download marfa-0.0.137-darwin-arm64.tar.gz"))
        #expect(failed.code == nil)
    }

    @Test func aFailureAfterTheDownloadIsInstalling() async throws {
        let refused = Scripted(
            lines: ["Downloading marfa 0.0.137 for darwin arm64...", "Checking who made this release with cosign..."],
            errors: ["marfa install: could not write to /tmp/bin. Choose another with MARFA_INSTALL_DIR."],
            end: .exited(1))
        let progress = Recorded<LocalMarfa.Progress>()
        let failed = try await failure(runner: installing(script: refused), progress: progress)
        #expect(
            failed.stage == .installing
                && failed.summary == "could not write to /tmp/bin. Choose another with MARFA_INSTALL_DIR.")
        #expect(progress.all.last == .installing(release: "0.0.137"))
    }

    @Test func aScriptThatEndsAtOnceWithoutAPrefixGivesItsLastLine() async throws {
        let refused = Scripted(errors: ["sh: curl: command not found", ""], end: .exited(127))
        let failed = try await failure(runner: installing(script: refused))
        #expect(failed.reason == "sh: curl: command not found" && failed.exitStatus == 127)
    }

    @Test func aScriptThatSaysNothingStillHasAReason() async throws {
        let failed = try await failure(runner: installing(script: Scripted(end: .exited(1))))
        #expect(failed.reason == "The install script ended with status 1 and gave no reason.")
    }

    @Test func theCommandLinesJSONRefusalGivesItsCodeAndMessage() async throws {
        let progress = Recorded<LocalMarfa.Progress>()
        let failed = try await failure(
            runner: installing(server: .refused(envelope, exit: 3)), progress: progress)
        #expect(
            failed.stage == .starting && failed.kind == .refused && failed.exitStatus == 3 && failed.code == "install")
        #expect(failed.summary == "the server did not become healthy in 120 seconds (no answer yet). Its log ends:")
        #expect(failed.reason.hasSuffix("marfa-server: listening"))
        #expect(progress.all.last == .starting)
    }

    @Test func aRefusalThatIsNotJSONGivesItsLastLine() async throws {
        let failed = try await failure(
            runner: installing(server: Scripted(errors: ["marfa: something broke"], end: .exited(1))))
        #expect(failed.reason == "something broke" && failed.code == nil)
    }

    @Test(arguments: ["", "Installed!\nnot json", "{\"installed\": true}"])
    func anAnswerThatIsNotAReportIsUnreadable(printed: String) async throws {
        let failed = try await failure(runner: installing(server: .json(printed)))
        #expect(failed.stage == .starting && failed.kind == .unreadable && failed.exitStatus == 0)
    }

    @Test func aKilledProgramSaysSo() async throws {
        let failed = try await failure(runner: installing(server: Scripted(end: .signaled(9))))
        #expect(failed.stage == .starting && failed.kind == .killed && failed.exitStatus == nil)
    }

    @Test func aProgramThatRunsTooLongIsStoppedAndSaysSo() async throws {
        let failed = try await failure(runner: installing(server: Scripted(end: .timedOut)))
        #expect(failed.stage == .starting && failed.kind == .timedOut)
    }

    @Test func aMissingProgramIsNotStarted() async throws {
        let failed = try await failure(
            runner: installing(server: Scripted(launchFailure: "/tmp/bin/marfa could not be started: No such file")))
        #expect(failed.stage == .starting && failed.kind == .notStarted)
    }

    @Test func eachRunHasATimeLimit() async throws {
        let runner = installing()
        _ = try await LocalMarfa(
            configuration: configuration(try temporaryRoot()), runner: runner, fetcher: FakeFetcher()
        )
        .install()
        #expect(runner.runs.map(\.timeLimit) == [.seconds(900), .seconds(300)])
    }

    @Test func aCancelWhileTheServerStartsEndsAsCanceled() async throws {
        let runner = installing(server: Scripted(hangs: true))
        let progress = Recorded<LocalMarfa.Progress>()
        let local = LocalMarfa(
            configuration: configuration(try temporaryRoot()), runner: runner, fetcher: FakeFetcher())
        let task = Task { try await local.install { progress.add($0) } }
        while progress.all.last != .starting { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        let result = await task.result
        guard case .failure(let error) = result, let failed = error as? InstallFailure else {
            Issue.record("the install was not canceled")
            return
        }
        #expect(failed.stage == .starting && failed.kind == .canceled)
    }

    @Test func aCancelMidDownloadEndsAsCanceledAndRunsNothing() async throws {
        let runner = installing()
        let fetcher = FakeFetcher { _ in nil }
        let local = LocalMarfa(configuration: configuration(try temporaryRoot()), runner: runner, fetcher: fetcher)
        let task = Task { try await local.install() }
        while fetcher.fetched.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        guard case .failure(let error) = await task.result, let failed = error as? InstallFailure else {
            Issue.record("the install was not canceled")
            return
        }
        #expect(failed.stage == .downloading && failed.kind == .canceled)
        #expect(runner.runs.isEmpty)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct LocalMarfaCommandTests {
    @Test func aSetupLinkComesThroughThePrivateSocket() async throws {
        let root = try temporaryRoot()
        let runner = FakeRunner { _ in
            .json(
                #"{"ticket":"abc","url":"http://localhost:8642/setup#handoff=abc","expires_at":"2026-12-08T10:05:00Z"}"#
            )
        }
        let link = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
            .setupLink(for: try shown(root))
        #expect(link?.url.absoluteString == "http://localhost:8642/setup#handoff=abc")
        #expect(link?.expiresAt == Date(timeIntervalSince1970: 1_796_724_300))
        #expect(
            runner.runs.first?.arguments == [
                "--socket", root.appending(path: "marfa-server/data/control/marfa.sock").path, "setup", "open",
                "--no-browser",
                "--json",
            ])
    }

    @Test(arguments: [
        #"{"error":{"code":"owner_exists","message":"This instance has already been claimed."},"exit":1}"#,
        #"{"error":{"code":"conflict","message":"claimed","server":{"status":409,"code":"owner_exists"}},"exit":1}"#,
    ])
    func aClaimedInstanceHasNoSetupLink(refusal: String) async throws {
        let root = try temporaryRoot()
        let runner = FakeRunner { _ in .refused(refusal, exit: 1) }
        #expect(
            try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
                .setupLink(for: try shown(root)) == nil)
    }

    @Test func aSetupLinkThatCannotBeMadeSaysWhy() async throws {
        let runner = FakeRunner { _ in
            .refused(#"{"error":{"code":"io","message":"the socket refused the connection"},"exit":1}"#, exit: 1)
        }
        let root = try temporaryRoot()
        await #expect {
            _ = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
                .setupLink(for: try shown(root))
        } throws: { error in
            (error as? InstallFailure)?.stage == .setupLink && (error as? InstallFailure)?.code == "io"
        }
    }

    @Test(arguments: [[], ["marfa"]])
    func aFolderWithNoInstallIsNotInstalledWithoutRunningAnything(present: [String]) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try programs(root, present)
        let runner = FakeRunner()
        let status = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
            .status()
        #expect(status == .notInstalled && runner.runs.isEmpty)
    }

    @Test func statusReadsTheReport() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try programs(root, ["marfa"])
        try installed(root, name: "marfa-test")
        let runner = FakeRunner { _ in .json(statusReport) }
        guard
            case .installed(let found, let status) = try await LocalMarfa(
                configuration: configuration(root), runner: runner, fetcher: FakeFetcher()
            ).status()
        else {
            Issue.record("not installed")
            return
        }
        let folder = root.appending(path: "marfa-server")
        #expect(
            runner.runs.map(\.arguments) == [["server", "status", "--json", "--dir", folder.path]])
        #expect(found.folder.path == folder.path && found.name == "marfa-test" && found.release == "0.0.137")
        #expect(found.program.path == root.appending(path: "bin/marfa").path && !found.isFromHomebrew)
        #expect(found.log.path == root.appending(path: "home/Library/Logs/Marfa/marfa-test.log").path)
        #expect(status.running && status.answering && status.healthy && status.claimed == false)
        #expect(status.health == ServerStatus.Health(http: 200, status: "ok", problems: []))
        #expect(status.release == "0.0.137" && status.runningRelease == "0.0.137" && status.port == 8642)
        #expect(status.autostart == "off" && status.log.isEmpty && status.address == "http://localhost:8642")
        #expect(status.service == "the launchd agent so.marfa.server.marfa-test")
    }

    @Test func aRemovedInstallWithItsDataKeptSaysSoWithoutRunningAnything() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try programs(root, ["marfa"])
        try installSettings(root, name: "marfa-test")
        try launchAgent(name: "marfa", marfa: "/x/marfa", dir: "/srv/other", in: launchAgents(root))
        let runner = FakeRunner { _ in .json(statusReport) }
        let status = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
            .status()
        #expect(status == .removedKeepingData && runner.runs.isEmpty)
    }

    @Test func keptDataWhoseLaunchAgentCannotBeReadStopsAnInstall() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try shown(root)
        try Data("not a plist".utf8).write(to: launchAgents(root).appending(path: "so.marfa.server.marfa.plist"))
        let runner = FakeRunner { _ in .json(statusReport) }
        await #expect {
            _ = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
                .install()
        } throws: { error in
            (error as? InstallFailure)?.kind.found?.name == "marfa"
        }
        #expect(runner.runs.allSatisfy { $0.arguments.contains("status") })
    }

    @Test(arguments: [false, true])
    func anInstallWithItsLaunchAgentIsRead(atLogin: Bool) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try programs(root, ["marfa"])
        try installSettings(root, name: "marfa-test")
        let folder = root.appending(path: "marfa-server")
        try launchAgent(
            name: "marfa-test", marfa: root.appending(path: "bin/marfa").path, dir: folder.path,
            in: atLogin ? launchAgents(root) : folder)
        let runner = FakeRunner { _ in .json(statusReport) }
        let status = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
            .status()
        guard case .installed = status else {
            Issue.record("not read as installed: \(status)")
            return
        }
        #expect(runner.runs.count == 1)
    }

    @Test func startStopRestartAndUpgradeRunTheirCommands() async throws {
        let root = try temporaryRoot()
        let runner = FakeRunner { run in
            run.arguments[1] == "upgrade"
                ? .json(
                    #"{"name":"marfa","from":"0.0.136","release":"0.0.137","runtime":"native","changed":true,"database_update":null,"log_read":true}"#
                )
                : .json(#"{"name":"marfa","stopped":true}"#)
        }
        let local = LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
        let marfa = try shown(root)
        try await local.start(marfa)
        try await local.stop(marfa)
        try await local.restart(marfa)
        let moved = try await local.upgrade(marfa)
        let dir = root.appending(path: "marfa-server").path
        #expect(
            runner.runs.map(\.arguments)
                == ["start", "stop", "restart", "upgrade"].map {
                    ["server", $0, "--json", "--dir", dir]
                })
        #expect(moved == UpgradeReport(from: "0.0.136", release: "0.0.137", changed: true))
    }

    @Test func aStartThatFailsSaysWhy() async throws {
        let runner = FakeRunner { _ in
            .refused(
                #"{"error":{"code":"usage","message":"this install runs 0.0.136 and this marfa is 0.0.137"},"exit":2}"#,
                exit: 2)
        }
        let root = try temporaryRoot()
        await #expect {
            try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
                .start(try shown(root))
        } throws: { error in
            let failed = error as? InstallFailure
            return failed?.stage == .start && failed?.exitStatus == 2
                && failed?.summary.hasPrefix("this install runs") == true
        }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct LocalMarfaRemoveTests {
    @Test func removingUninstallsKeepingTheDataThenDeletesTheServerAndCloudflaredButKeepsMarfa() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try programs(root, ["marfa", "marfa-server", "cloudflared", "other"])
        let marfa = try shown(root)
        let runner = FakeRunner { _ in .json(#"{"name":"marfa","stopped":true,"data_deleted":false}"#) }
        let removed = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
            .remove(marfa)
        #expect(
            runner.runs.map(\.arguments) == [
                ["server", "uninstall", "--yes", "--json", "--dir", root.appending(path: "marfa-server").path]
            ])
        #expect(!runner.runs[0].arguments.contains("--delete-data"))
        #expect(try left(root) == ["marfa", "other"])
        #expect(
            removed
                == RemoveReport(
                    keptFolder: marfa.folder, deleted: ["marfa-server", "cloudflared"], kept: [], keptFor: []))
    }

    @Test func removingKeepsTheProgramsAnotherInstallRunsFrom() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try programs(root, ["marfa", "marfa-server", "cloudflared"])
        let marfa = try shown(root)
        let bin = root.appending(path: "bin").path
        try FileManager.default.createSymbolicLink(
            atPath: root.appending(path: "linked").path, withDestinationPath: bin)
        let agents = launchAgents(root)
        try launchAgent(name: "work", marfa: "\(bin)/marfa", dir: "/srv/work & <play>", in: agents)
        try launchAgent(
            name: "linked", marfa: root.appending(path: "linked/marfa").path, dir: "/srv/linked", in: agents)
        try launchAgent(name: "elsewhere", marfa: "/opt/other/bin/marfa", dir: "/srv/elsewhere", in: agents)
        try Data("<plist/>".utf8).write(to: agents.appending(path: "so.marfa.connector-host.plist"))
        let runner = FakeRunner { _ in .json(#"{"name":"marfa","stopped":true,"data_deleted":false}"#) }
        let removed = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
            .remove(marfa)
        #expect(try left(root) == ["cloudflared", "marfa", "marfa-server"])
        #expect(
            removed
                == RemoveReport(
                    keptFolder: marfa.folder, deleted: [], kept: ["marfa-server", "cloudflared"],
                    keptFor: ["so.marfa.server.linked", "so.marfa.server.work"]))
    }

    @Test func aSecondLaunchAgentForTheSameFolderKeepsThePrograms() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try programs(root, ["marfa", "marfa-server", "cloudflared"])
        let marfa = try shown(root)
        try launchAgent(
            name: "twin", marfa: marfa.program.plainPath, dir: marfa.folder.plainPath, in: launchAgents(root))
        let runner = FakeRunner { _ in .json(#"{"name":"marfa","stopped":true,"data_deleted":false}"#) }
        let removed = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
            .remove(marfa)
        #expect(try left(root) == ["cloudflared", "marfa", "marfa-server"])
        #expect(removed.keptFor == ["so.marfa.server.twin"])
    }

    @Test func aLaunchAgentThatStartsByTheLauncherKeepsTheProgramsItRunsAndTheLauncher() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try programs(root, ["marfa", "marfa-server", "cloudflared"])
        let marfa = try shown(root)
        let launcher = root.appending(path: "home/Library/Application Support/Marfa/marfa")
        try FileManager.default.createDirectory(
            at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: launcher.path, contents: Data("x".utf8))
        try launchAgent(
            name: "work", marfa: root.appending(path: "bin/marfa").path, launcher: launcher.path, dir: "/srv/work",
            in: launchAgents(root))
        let runner = FakeRunner { _ in .json(#"{"name":"marfa","stopped":true,"data_deleted":false}"#) }
        let removed = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
            .remove(marfa)
        #expect(try left(root) == ["cloudflared", "marfa", "marfa-server"])
        #expect(removed.keptFor == ["so.marfa.server.work"])
        #expect(FileManager.default.fileExists(atPath: launcher.path))
    }

    @Test func aLaunchAgentThatStartsByTheLauncherOnOtherProgramsKeepsNothing() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try programs(root, ["marfa", "marfa-server", "cloudflared"])
        let marfa = try shown(root)
        try launchAgent(
            name: "elsewhere", marfa: "/opt/other/bin/marfa",
            launcher: root.appending(path: "home/Library/Application Support/Marfa/marfa").path, dir: "/srv/elsewhere",
            in: launchAgents(root))
        let runner = FakeRunner { _ in .json(#"{"name":"marfa","stopped":true,"data_deleted":false}"#) }
        let removed = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
            .remove(marfa)
        #expect(try left(root) == ["marfa"])
        #expect(removed.keptFor.isEmpty)
    }

    @Test func anotherInstallsBinaryLaunchAgentKeepsThePrograms() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try programs(root, ["marfa", "marfa-server", "cloudflared"])
        let marfa = try shown(root)
        let agents = launchAgents(root)
        try launchAgent(name: "work", marfa: root.appending(path: "bin/marfa").path, dir: "/srv/work", in: agents)
        let file = agents.appending(path: "so.marfa.server.work.plist")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil)
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: file)
        let runner = FakeRunner { _ in .json(#"{"name":"marfa","stopped":true,"data_deleted":false}"#) }
        let removed = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
            .remove(marfa)
        #expect(try left(root) == ["cloudflared", "marfa", "marfa-server"])
        #expect(removed.keptFor == ["so.marfa.server.work"])
    }

    @Test func aLaunchAgentThatCannotBeReadKeepsThePrograms() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try programs(root, ["marfa", "marfa-server", "cloudflared"])
        let marfa = try shown(root)
        let agents = launchAgents(root)
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        try Data("not a plist".utf8).write(to: agents.appending(path: "so.marfa.server.broken.plist"))
        try Data("not a plist".utf8).write(to: agents.appending(path: "so.marfa.server.marfa.plist"))
        let runner = FakeRunner { _ in .json(#"{"name":"marfa","stopped":true,"data_deleted":false}"#) }
        let removed = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
            .remove(marfa)
        #expect(try left(root) == ["cloudflared", "marfa", "marfa-server"])
        #expect(removed.keptFor == ["so.marfa.server.broken"])
    }

    @Test func launchAgentsThatCannotBeListedKeepThePrograms() async throws {
        let root = try temporaryRoot()
        let agents = launchAgents(root)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agents.path)
            try? FileManager.default.removeItem(at: root)
        }
        try programs(root, ["marfa", "marfa-server"])
        let marfa = try shown(root)
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: agents.path)
        let runner = FakeRunner { _ in .json(#"{"name":"marfa","stopped":true,"data_deleted":false}"#) }
        let removed = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
            .remove(marfa)
        #expect(try left(root) == ["marfa", "marfa-server"])
        #expect(removed.keptFor == [agents.path])
    }

    @Test func anotherInstallOnOtherProgramsKeepsNothing() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try programs(root, ["marfa", "marfa-server"])
        let marfa = try shown(root)
        try launchAgent(name: "elsewhere", marfa: "/opt/other/bin/marfa", dir: "/srv/elsewhere", in: launchAgents(root))
        let runner = FakeRunner { _ in .json(#"{"name":"marfa","stopped":true,"data_deleted":false}"#) }
        let removed = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
            .remove(marfa)
        #expect(try left(root) == ["marfa"])
        #expect(removed == RemoveReport(keptFolder: marfa.folder, deleted: ["marfa-server"], kept: [], keptFor: []))
    }

    @Test func removingDeletesThisInstallsKeptProgramsAndLeavesAnotherInstallsInTheSameFolder() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ours = [
            ".marfa.ran.marfa", ".marfa-server.ran.marfa", ".cloudflared.ran.marfa", ".marfa-server.ran.marfa.4242",
        ]
        let theirs = [
            ".marfa.ran.work", ".marfa-server.ran.work", ".marfa-server.ran.work.77", ".marfa-server.ran.marfa-2",
        ]
        try programs(root, ["marfa", "marfa-server", "cloudflared"] + ours + theirs)
        let marfa = try shown(root)
        let runner = FakeRunner { _ in .json(#"{"name":"marfa","stopped":true,"data_deleted":false}"#) }
        let removed = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
            .remove(marfa)
        #expect(try left(root) == (["marfa"] + theirs).sorted())
        #expect(removed.deleted == ["marfa-server", "cloudflared"] + ours.sorted())
        #expect(removed.kept.isEmpty && removed.keptFor.isEmpty)
    }

    @Test func removingDeletesThisInstallsKeptProgramsWhileAnotherInstallRunsFromTheFolder() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ours = [".marfa-server.ran.marfa", ".marfa-server.ran.marfa.4242"]
        let theirs = [".marfa-server.ran.work"]
        try programs(root, ["marfa", "marfa-server"] + ours + theirs)
        let marfa = try shown(root)
        try launchAgent(
            name: "work", marfa: root.appending(path: "bin/marfa").path, dir: "/srv/work", in: launchAgents(root))
        let runner = FakeRunner { _ in .json(#"{"name":"marfa","stopped":true,"data_deleted":false}"#) }
        let removed = try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
            .remove(marfa)
        #expect(try left(root) == (["marfa", "marfa-server"] + theirs).sorted())
        #expect(removed.deleted == ours.sorted())
        #expect(removed.kept == ["marfa-server"])
        #expect(removed.keptFor == ["so.marfa.server.work"])
    }

    @Test func aRefusedUninstallDeletesNothing() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try programs(root, ["marfa", "marfa-server", "cloudflared"])
        let marfa = try shown(root)
        let runner = FakeRunner { _ in
            .refused(
                #"{"error":{"code":"install","message":"launchd still holds so.marfa.server.marfa after it was unloaded"},"exit":3}"#,
                exit: 3)
        }
        await #expect {
            try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher())
                .remove(marfa)
        } throws: { error in
            (error as? InstallFailure)?.stage == .removing && (error as? InstallFailure)?.exitStatus == 3
        }
        #expect(try left(root) == ["cloudflared", "marfa", "marfa-server"])
    }

    @Test func removingAgainDeletesTheProgramsThatTheFirstTryLeft() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try programs(root, ["marfa", "marfa-server"])
        let marfa = try shown(root)
        try FileManager.default.removeItem(at: launchAgents(root))
        let runner = FakeRunner { _ in .json(#"{"name":"marfa","stopped":true,"data_deleted":false}"#) }
        try await LocalMarfa(configuration: configuration(root), runner: runner, fetcher: FakeFetcher()).remove(marfa)
        #expect(try left(root) == ["marfa"])
    }
}

func programs(_ root: URL, _ names: [String]) throws {
    let bin = root.appending(path: "bin", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    for name in names {
        FileManager.default.createFile(atPath: bin.appending(path: name).path, contents: Data("x".utf8))
    }
}

private func left(_ root: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "bin").path).sorted()
}
#endif
