#if os(macOS)
import Foundation
import Testing

@testable import MarfaInstall

private let hostStatus = """
    {"linked": true, "name": "studio", "id": "019a1950-3b30-7000-8000-0000000000aa", "origin": "https://mira.marfa.so",
     "release": "0.0.27", "files": "/tmp/host", "daily_updates": true,
     "service": {"installed": true, "file": "/tmp/home/Library/LaunchAgents/so.marfa.connector-host.plist"},
     "running": true, "pid": 4242, "polled_at": "2026-12-08T10:05:00.000Z", "poll_error": null, "added_later": {"x": 1}}
    """

private func hostConfiguration(_ root: URL) throws -> InstallConfiguration {
    var settings = configuration(root)
    settings.connectorHostHome = root.appending(path: "host", directoryHint: .isDirectory)
    let link = settings.connectorHost
    try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    return settings
}

private func linkHost(_ settings: InstallConfiguration) {
    FileManager.default.createFile(atPath: settings.connectorHost.path, contents: Data("x".utf8))
}

@Suite(.timeLimit(.minutes(1)))
struct LocalConnectorHostTests {
    @Test func installsWithTheLinkAndPassesTheRestToTheHost() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = try hostConfiguration(root)
        let runner = FakeRunner()
        let fetcher = FakeFetcher()
        let progress = Recorded<LocalConnectorHost.Progress>()
        let link = try #require(URL(string: "https://mira.marfa.so/hosts/redeem#t=abc"))
        try await LocalConnectorHost(configuration: settings, runner: runner, fetcher: fetcher).install(
            link: link, arguments: ["--no-service"]
        ) { progress.add($0) }
        #expect(fetcher.fetched == [settings.hostInstallScript])
        #expect(
            settings.hostInstallScript.absoluteString
                == "https://github.com/withmarfa/plugins/releases/latest/download/install-host.sh")
        #expect(progress.all == [.downloading, .installing])
        let run = try #require(runner.runs.first)
        #expect(run.executable.path == "/bin/sh")
        #expect(Array(run.arguments.dropFirst()) == [link.absoluteString, "--no-service"])
        #expect(
            run.environment == [
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
                "HOME": root.appending(path: "home").path,
                "MARFA_CONNECTOR_HOST_HOME": root.appending(path: "host").path,
            ])
    }

    @Test func theInstallsWarningsReachTheCaller() async throws {
        let runner = FakeRunner { _ in
            Scripted(
                lines: ["Installed marfa-connector-host 0.0.27.", "Warning: the service could not start yet."],
                errors: ["Warning: the link expires in a minute."])
        }
        let progress = Recorded<LocalConnectorHost.Progress>()
        try await LocalConnectorHost(
            configuration: try hostConfiguration(try temporaryRoot()), runner: runner, fetcher: FakeFetcher()
        )
        .install(link: URL(string: "https://m.example/l")!) { progress.add($0) }
        #expect(
            progress.all == [
                .downloading, .installing, .warning("the service could not start yet."),
                .warning("the link expires in a minute."),
            ])
    }

    @Test func aFailedInstallGivesTheHostsReason() async throws {
        let runner = FakeRunner { _ in
            Scripted(
                errors: ["marfa-connector-host: The checksum of host-darwin-arm64.tar.gz does not match."],
                end: .exited(1))
        }
        await #expect {
            try await LocalConnectorHost(
                configuration: try hostConfiguration(try temporaryRoot()), runner: runner, fetcher: FakeFetcher()
            )
            .install(link: URL(string: "https://m.example/l")!)
        } throws: { error in
            let failed = error as? InstallFailure
            return failed?.stage == .installing
                && failed?.reason == "The checksum of host-darwin-arm64.tar.gz does not match."
        }
    }

    @Test func noLinkedHostIsNotInstalledAndRunsNothing() async throws {
        let runner = FakeRunner()
        let host = LocalConnectorHost(
            configuration: try hostConfiguration(try temporaryRoot()), runner: runner, fetcher: FakeFetcher())
        #expect(try await host.status() == nil)
        try await host.remove()
        #expect(runner.runs.isEmpty)
    }

    @Test func statusReadsTheHostsReportWithFieldsAddedLater() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = try hostConfiguration(root)
        linkHost(settings)
        let runner = FakeRunner { _ in .json(hostStatus) }
        let status = try #require(
            try await LocalConnectorHost(configuration: settings, runner: runner, fetcher: FakeFetcher()).status())
        #expect(runner.runs.first?.executable.path == root.appending(path: "home/.local/bin/marfa-connector-host").path)
        #expect(runner.runs.first?.arguments == ["status", "--json"])
        #expect(status.linked && status.running && status.dailyUpdates && status.pid == 4242)
        #expect(status.name == "studio" && status.origin == "https://mira.marfa.so" && status.release == "0.0.27")
        #expect(status.service?.installed == true && status.pollError == nil)
        #expect(status.polledAt == Date(timeIntervalSince1970: 1_796_724_300))
    }

    @Test func anUnlinkedHostWithNoServiceReads() throws {
        let unlinked =
            #"{"linked": false, "name": null, "id": null, "origin": null, "release": null, "files": "/h", "daily_updates": false, "service": null, "running": false, "pid": null, "polled_at": null, "poll_error": null}"#
        let status = try JSONDecoder().decode(ConnectorHostStatus.self, from: Data(unlinked.utf8))
        #expect(!status.linked && status.service == nil && !status.running && status.polledAt == nil)
    }

    @Test func updatesAreCheckedInstalledAndTurnedOnOrOff() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = try hostConfiguration(root)
        linkHost(settings)
        let runner = FakeRunner { run in
            run.arguments.first == "update" && run.arguments.contains("--check")
                ? .json(#"{"release": "0.0.27", "newest": "0.0.28", "available": true}"#) : Scripted()
        }
        let host = LocalConnectorHost(configuration: settings, runner: runner, fetcher: FakeFetcher())
        let update = try await host.checkForUpdate()
        try await host.update()
        try await host.setDailyUpdates(false)
        try await host.setDailyUpdates(true)
        try await host.remove()
        #expect(update == ConnectorHostUpdate(release: "0.0.27", newest: "0.0.28", available: true))
        #expect(
            runner.runs.map(\.arguments) == [
                ["update", "--check", "--json"], ["update"], ["updates", "off"], ["updates", "on"],
                ["uninstall", "--yes"],
            ])
        #expect(
            runner.runs.allSatisfy { $0.environment["MARFA_CONNECTOR_HOST_HOME"] == root.appending(path: "host").path })
        #expect(runner.runs.allSatisfy { $0.environment["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin" })
    }

    @Test func aFailedCheckSaysWhy() async throws {
        let root = try temporaryRoot()
        let settings = try hostConfiguration(root)
        linkHost(settings)
        let runner = FakeRunner { _ in
            Scripted(errors: ["Could not ask GitHub for the newest release."], end: .exited(1))
        }
        await #expect {
            _ = try await LocalConnectorHost(configuration: settings, runner: runner, fetcher: FakeFetcher())
                .checkForUpdate()
        } throws: { error in
            (error as? InstallFailure)?.reason == "Could not ask GitHub for the newest release."
                && (error as? InstallFailure)?.stage == .connectorHostUpdate
        }
    }
}
#endif
