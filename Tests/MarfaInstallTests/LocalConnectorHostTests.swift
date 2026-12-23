#if os(macOS)
import Foundation
import Marfa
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
        let release = FakeRelease()
        let fetcher = FakeFetcher(release)
        let checker = FakeChecker(release)
        let progress = Recorded<LocalConnectorHost.Progress>()
        let link = try #require(URL(string: "https://mira.marfa.so/hosts/redeem#t=abc"))
        let host = LocalConnectorHost(configuration: settings, runner: runner, fetcher: fetcher, checker: checker)
        let checked = try await host.checkRelease { progress.add($0) }
        #expect(checked.version == "0.0.137" && checked.isProved)
        #expect(progress.all == [.downloading] && runner.runs.isEmpty)
        try await host.install(checked, link: link, arguments: ["--no-service"]) { progress.add($0) }
        let files = "https://github.com/withmarfa/plugins/releases/download/v0.0.137/"
        #expect(
            fetcher.requests.map { "\($0.address.absoluteString) \($0.limit ?? 0)" } == [
                "https://github.com/withmarfa/plugins/releases/latest 0", files + "install-host.sh 1048576",
                files + "attestation.sigstore.json 4194304", files + "checksums.txt 65536",
            ])
        #expect(
            checker.checks == [
                FakeChecker.Check(
                    repository: .plugins, release: "0.0.137", bundle: release.proof, file: release.hostChecksumsDigest)
            ])
        #expect(progress.all == [.downloading, .installing])
        let run = try #require(runner.runs.first)
        #expect(run.executable.path == "/bin/sh")
        #expect(Array(run.arguments.dropFirst()) == [link.absoluteString, "--no-service"])
        #expect(
            run.environment == [
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
                "HOME": root.appending(path: "home").path,
                "MARFA_CONNECTOR_HOST_HOME": root.appending(path: "host").path,
                "MARFA_CONNECTOR_HOST_VERSION": "0.0.137",
                "MARFA_CONNECTOR_HOST_CHECKSUMS_SHA256": release.hostChecksumsDigest.sha256,
            ])
    }

    // As an app does it: the one-time link is made only from a checked release.
    private func install(_ host: LocalConnectorHost, makingLink: () -> URL) async throws(InstallFailure) {
        let release = try await host.checkRelease()
        try await host.install(release, link: makingLink())
    }

    @Test func aReleaseThatIsRefusedOrCannotBeProvedMakesNoLink() async throws {
        let settings = configuration(URL(filePath: "/nowhere"))
        let links = Recorded<URL>()
        let runner = FakeRunner()
        func makeLink() -> URL {
            links.add(URL(filePath: "/link"))
            return URL(filePath: "/link")
        }
        var unavailable = FakeRelease()
        unavailable.answers["attestation.sigstore.json"] = .failure(.offline)
        var altered = FakeRelease()
        altered.answers["install-host.sh"] = .success(Data("#!/bin/sh\necho changed\n".utf8))
        for (release, refusal, kind) in [
            (FakeRelease(), "It does not hold.", InstallFailure.Kind.proofFailed),
            (altered, nil, .proofFailed), (unavailable, nil, .proofUnavailable),
        ] {
            let host = LocalConnectorHost(
                configuration: settings, runner: runner, fetcher: FakeFetcher(release),
                checker: FakeChecker(refusing: refusal), proofDownload: .withoutWaiting)
            let failed = await #expect(throws: InstallFailure.self) { try await install(host, makingLink: makeLink) }
            #expect(failed?.kind == kind && failed?.stage == .downloading)
        }
        #expect(links.all.isEmpty && runner.runs.isEmpty)
        // The witness: a release that holds makes the link, and it is spent.
        try await install(
            LocalConnectorHost(configuration: settings, runner: runner, fetcher: FakeFetcher()), makingLink: makeLink)
        #expect(links.all.count == 1 && runner.runs.count == 1)
    }

    @Test func theScriptThatRunsIsTheOneCheckedThoughTheServerThenServesAnother() async throws {
        let release = FakeRelease()
        let later = Recorded<Data>()
        let fetcher = FakeFetcher { address in
            address.lastPathComponent == "install-host.sh"
                ? .success(later.all.last ?? release.hostScript) : release.answer(address)
        }
        let ran = Recorded<Data>()
        let runner = FakeRunner { run in
            Scripted(during: { _ in ran.add((try? Data(contentsOf: URL(filePath: run.arguments[0]))) ?? Data()) })
        }
        let host = LocalConnectorHost(
            configuration: configuration(URL(filePath: "/nowhere")), runner: runner, fetcher: fetcher)
        let checked = try await host.checkRelease()
        later.add(Data("#!/bin/sh\necho later\n".utf8))
        let asked = fetcher.requests.count
        try await host.install(checked, link: URL(filePath: "/"))
        #expect(ran.all == [release.hostScript])
        #expect(fetcher.requests.count == asked)
        // The witness: the server does serve the other script now, which a new check refuses.
        await #expect(throws: InstallFailure.self) { _ = try await host.checkRelease() }
    }

    @Test func aReleaseCheckedWithoutItsProofInstallsOnlyWhileNoneIsRequired() async throws {
        var settings = configuration(URL(filePath: "/nowhere"))
        settings.requireReleaseProof = false
        var release = FakeRelease()
        release.answers["attestation.sigstore.json"] = .failure(.offline)
        let runner = FakeRunner()
        let warnings = Recorded<LocalConnectorHost.Progress>()
        let lax = LocalConnectorHost(configuration: settings, runner: runner, fetcher: FakeFetcher(release))
        let checked = try await lax.checkRelease { warnings.add($0) }
        #expect(!checked.isProved && warnings.all.count == 2)
        settings.requireReleaseProof = true
        let strict = LocalConnectorHost(configuration: settings, runner: runner, fetcher: FakeFetcher(release))
        let failed = await #expect(throws: InstallFailure.self) {
            try await strict.install(checked, link: URL(filePath: "/"))
        }
        #expect(failed?.kind == .proofUnavailable && runner.runs.isEmpty)
        try await lax.install(checked, link: URL(filePath: "/"))
        #expect(runner.runs.count == 1)
    }

    @Test func aStandInReleaseInstallsNothing() async throws {
        let release = ConnectorHostRelease.unchecked(version: "0.0.99", isProved: true)
        #expect(release.version == "0.0.99" && release.isProved)
        #expect(!ConnectorHostRelease.unchecked(version: "0.0.99", isProved: false).isProved)
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let failed = await #expect(throws: InstallFailure.self) {
            try await LocalConnectorHost(configuration: hostConfiguration(root)).install(
                release, link: URL(filePath: "/"))
        }
        #expect(failed?.reason == "a stand-in release installs nothing.")
    }

    @Test func aFailedInstallGivesTheHostsReason() async throws {
        let runner = FakeRunner { _ in
            Scripted(
                errors: ["marfa-connector-host: GitHub's proof of who built the connector host does not hold."],
                end: .exited(1))
        }
        await #expect {
            try await LocalConnectorHost(
                configuration: try hostConfiguration(try temporaryRoot()), runner: runner, fetcher: FakeFetcher()
            )
            .checkAndInstall(link: URL(string: "https://m.example/l")!)
        } throws: { error in
            let failed = error as? InstallFailure
            return failed?.stage == .installing
                && failed?.reason == "GitHub's proof of who built the connector host does not hold."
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
