#if os(macOS)
import Foundation
import Marfa
import Testing

@testable import MarfaInstall

enum Install: CaseIterable, Sendable, CustomTestStringConvertible {
    case marfa
    case connectorHost

    var testDescription: String { self == .marfa ? "Marfa" : "the connector host" }
    var repository: ReleaseRepository { self == .marfa ? .marfa : .plugins }
    var versionVariable: String { self == .marfa ? "MARFA_VERSION" : "MARFA_CONNECTOR_HOST_VERSION" }
    var digestVariable: String {
        self == .marfa ? "MARFA_CHECKSUMS_SHA256" : "MARFA_CONNECTOR_HOST_CHECKSUMS_SHA256"
    }
    var named: String { self == .marfa ? "Marfa release" : "Connector host release" }

    func configure(_ settings: inout InstallConfiguration, release: String) {
        switch self {
        case .marfa: settings.release = release
        case .connectorHost: settings.connectorHostRelease = release
        }
    }

    // The failure, or `nil` once the install script ran and ended well.
    func run(
        _ settings: InstallConfiguration, runner: FakeRunner, fetcher: FakeFetcher, checker: FakeChecker,
        warnings: Recorded<String> = .init()
    ) async -> InstallFailure? {
        do throws(InstallFailure) {
            switch self {
            case .marfa:
                try await LocalMarfa(
                    configuration: settings, runner: runner, fetcher: fetcher, checker: checker,
                    proofDownload: .withoutWaiting
                )
                .installPrograms { if case .warning(let text) = $0 { warnings.add(text) } }
            case .connectorHost:
                let host = LocalConnectorHost(
                    configuration: settings, runner: runner, fetcher: fetcher, checker: checker,
                    proofDownload: .withoutWaiting)
                let release = try await host.checkRelease { if case .warning(let text) = $0 { warnings.add(text) } }
                try await host.install(release, link: URL(filePath: "/"))
            }
            return nil
        } catch {
            return error
        }
    }
}

private let refusal = "GitHub's proof of release 0.0.137's origin does not hold: it was not verified in full."

// GitHub's answers about the proof file itself, which a release published with its proof never gives.
private let missingProofs: [FetchFailure] = [
    .status(404, URL(filePath: "/proof")), .status(403, URL(filePath: "/proof")),
    .status(410, URL(filePath: "/proof")), .tooLarge,
]

private let unfetchedProofs: [FetchFailure] = [
    .offline, .status(408, URL(filePath: "/proof")), .status(429, URL(filePath: "/proof")),
    .status(500, URL(filePath: "/proof")), .status(503, URL(filePath: "/proof")),
]

@Suite(.timeLimit(.minutes(1)))
struct ReleaseProofTests {
    private let settings = configuration(URL(filePath: "/nowhere"))

    @Test(arguments: Install.allCases)
    func aScriptThatDoesNotMatchIsRefusedAndNothingRuns(_ install: Install) async throws {
        var release = FakeRelease()
        let name = install.repository.installScript(release.version)
        release.answers[name] = .success(Data("#!/bin/sh\necho changed\n".utf8))
        let runner = FakeRunner()
        let failed = try #require(
            await install.run(settings, runner: runner, fetcher: FakeFetcher(release), checker: FakeChecker()))
        #expect(failed.kind == .proofFailed && failed.stage == .downloading && failed.exitStatus == nil)
        #expect(failed.reason.hasPrefix("\(name) does not match"))
        #expect(runner.runs.isEmpty)
    }

    @Test(arguments: Install.allCases, [true, false])
    func aProofThatDoesNotHoldRefusesWhateverTheSettingAndNothingRuns(_ install: Install, required: Bool)
        async throws
    {
        var settings = settings
        settings.requireReleaseProof = required
        let runner = FakeRunner()
        let failed = try #require(
            await install.run(
                settings, runner: runner, fetcher: FakeFetcher(), checker: FakeChecker(refusing: refusal)))
        #expect(failed.kind == .proofFailed && failed.stage == .downloading)
        #expect(failed.reason == "\(refusal) Nothing was installed.")
        #expect(runner.runs.isEmpty)
    }

    @Test(arguments: Install.allCases, missingProofs)
    func aProofGitHubDoesNotServeRefusesWhateverTheSettingAndNothingRuns(_ install: Install, failure: FetchFailure)
        async throws
    {
        for required in [true, false] {
            var settings = settings
            settings.requireReleaseProof = required
            var release = FakeRelease()
            release.answers[install.repository.proof(release.version)] = .failure(failure)
            let runner = FakeRunner()
            let checker = FakeChecker()
            let fetcher = FakeFetcher(release)
            let failed = try #require(await install.run(settings, runner: runner, fetcher: fetcher, checker: checker))
            #expect(failed.kind == .proofFailed && failed.stage == .downloading, "required: \(required)")
            #expect(fetcher.tries(of: install.repository.proof(release.version)) == 1)
            #expect(
                failed.reason
                    == "\(install.named) 0.0.137 has no proof of who made it that can be checked, so nothing was "
                    + "installed. \(failure.reason)")
            #expect(runner.runs.isEmpty && checker.checks.isEmpty)
        }
    }

    @Test(arguments: Install.allCases, unfetchedProofs)
    func aProofThatCannotBeFetchedStopsTheInstallWhenRequired(_ install: Install, failure: FetchFailure)
        async throws
    {
        var release = FakeRelease()
        release.answers[install.repository.proof(release.version)] = .failure(failure)
        let runner = FakeRunner()
        let checker = FakeChecker()
        let fetcher = FakeFetcher(release)
        let failed = try #require(await install.run(settings, runner: runner, fetcher: fetcher, checker: checker))
        #expect(failed.kind == .proofUnavailable && failed.stage == .downloading)
        #expect(fetcher.tries(of: install.repository.proof(release.version)) == 3)
        #expect(failed.reason.hasPrefix("The proof of who made "))
        #expect(failed.reason.hasSuffix(" could not be fetched, so nothing was installed. \(failure.reason)"))
        #expect(runner.runs.isEmpty && checker.checks.isEmpty)
    }

    @Test(arguments: Install.allCases, unfetchedProofs)
    func aProofThatCannotBeFetchedRunsTheScriptUnprovenWithAWarningWhenNotRequired(
        _ install: Install, failure: FetchFailure
    ) async throws {
        var settings = settings
        settings.requireReleaseProof = false
        var release = FakeRelease()
        release.answers[install.repository.proof(release.version)] = .failure(failure)
        let runner = FakeRunner()
        let fetcher = FakeFetcher(release)
        let warnings = Recorded<String>()
        let failed = await install.run(
            settings, runner: runner, fetcher: fetcher, checker: FakeChecker(), warnings: warnings)
        #expect(failed == nil)
        let environment = try #require(runner.runs.first).environment
        #expect(environment[install.versionVariable] == "0.0.137")
        #expect(environment[install.digestVariable] == nil)
        let unproven =
            switch install {
            case .marfa:
                "The proof of who made Marfa release 0.0.137 could not be fetched, so its install script runs checked "
                    + "only against the release's own checksum file."
            case .connectorHost:
                "The proof of who made connector host release 0.0.137 could not be fetched, so its install script "
                    + "runs unchecked."
            }
        #expect(warnings.all == ["\(unproven) \(failure.reason)"])
        if install == .connectorHost {
            #expect(!fetcher.downloaded.map(\.lastPathComponent).contains("checksums.txt"))
        }
    }

    @Test(arguments: Install.allCases)
    func aProofFetchedOnTheSecondTryInstallsAsProved(_ install: Install) async throws {
        let release = FakeRelease()
        let proof = install.repository.proof(release.version)
        let busy = Recorded<URL>()
        let fetcher = FakeFetcher { address in
            guard address.lastPathComponent == proof, busy.all.isEmpty else { return release.answer(address) }
            busy.add(address)
            return .failure(.status(503, address))
        }
        let runner = FakeRunner()
        let warnings = Recorded<String>()
        let failed = await install.run(
            settings, runner: runner, fetcher: fetcher, checker: FakeChecker(), warnings: warnings)
        #expect(failed == nil && warnings.all.isEmpty)
        #expect(fetcher.tries(of: proof) == 2)
        #expect(runner.runs.first?.environment[install.digestVariable] != nil)
    }

    @Test(arguments: Install.allCases, [true, false])
    func aCancelWhileTheProofDownloadsEndsAsCanceledAndRunsNothing(_ install: Install, required: Bool) async throws {
        var settings = settings
        settings.requireReleaseProof = required
        let release = FakeRelease()
        let proof = install.repository.proof(release.version)
        let fetcher = FakeFetcher { $0.lastPathComponent == proof ? nil : release.answer($0) }
        let runner = FakeRunner()
        let installing = Task { await install.run(settings, runner: runner, fetcher: fetcher, checker: FakeChecker()) }
        // The cancel must land while the proof's answer is held, not before the proof is asked for.
        while !fetcher.fetched.map(\.lastPathComponent).contains(proof) { try await Task.sleep(for: .milliseconds(5)) }
        installing.cancel()
        let failed = try #require(await installing.value)
        #expect(failed.kind == .canceled && failed.stage == .downloading)
        #expect(runner.runs.isEmpty)
    }

    @Test(arguments: Install.allCases)
    func theNewestReleaseIsTheOneGitHubsLatestRedirectsTo(_ install: Install) async throws {
        var release = FakeRelease()
        release.version = "0.0.155"
        let runner = FakeRunner()
        let fetcher = FakeFetcher(release)
        #expect(await install.run(settings, runner: runner, fetcher: fetcher, checker: FakeChecker(release)) == nil)
        let first = try #require(fetcher.requests.first)
        #expect(first.limit == nil)
        #expect(first.address.absoluteString == "https://github.com\(install.repository.path)/releases/latest")
        #expect(
            fetcher.downloaded.allSatisfy {
                $0.absoluteString.hasPrefix("https://github.com\(install.repository.path)/releases/download/v0.0.155/")
            })
        #expect(runner.runs.first?.environment[install.versionVariable] == "0.0.155")
    }

    @Test(arguments: Install.allCases)
    func aConfiguredReleaseIsInstalledWithoutAskingForTheNewest(_ install: Install) async throws {
        var settings = settings
        install.configure(&settings, release: "0.0.142")
        var release = FakeRelease()
        release.version = "0.0.142"
        let runner = FakeRunner()
        let fetcher = FakeFetcher(release)
        #expect(await install.run(settings, runner: runner, fetcher: fetcher, checker: FakeChecker(release)) == nil)
        #expect(fetcher.requests.allSatisfy { $0.limit != nil })
        #expect(runner.runs.first?.environment[install.versionVariable] == "0.0.142")
    }

    @Test(
        arguments: Install.allCases,
        [
            "REPO/releases", "REPO/releases/tag/latest", "REPO/releases/tag/v0.0.155-rc.1", "REPO/releases/tag/v",
            "REPO/releases/tag/v0.0.155%EF%B8%8F", "/withmarfa/other/releases/tag/v0.0.155",
        ])
    func aLatestRedirectThatNamesNoReleaseRunsNothing(_ install: Install, path: String) async throws {
        let runner = FakeRunner()
        let destination = try #require(
            URL(string: "https://github.com" + path.replacing("REPO", with: install.repository.path)))
        var release = FakeRelease()
        release.latest = .success(destination)
        let fetcher = FakeFetcher(release)
        let failed = try #require(await install.run(settings, runner: runner, fetcher: fetcher, checker: FakeChecker()))
        #expect(failed.kind == .network && failed.stage == .downloading)
        #expect(fetcher.requests.count == 1 && runner.runs.isEmpty)
    }

    @Test(arguments: Install.allCases)
    func aNewestReleaseThatCannotBeAskedForRunsNothing(_ install: Install) async throws {
        let runner = FakeRunner()
        var release = FakeRelease()
        release.latest = .failure(.offline)
        let fetcher = FakeFetcher(release)
        let failed = try #require(await install.run(settings, runner: runner, fetcher: fetcher, checker: FakeChecker()))
        #expect(failed.kind == .network && failed.reason == "offline")
        #expect(runner.runs.isEmpty)
    }

    @Test(
        arguments: Install.allCases,
        [
            "", "0.0.x", "v0.0.1", ".0.1", "0.1.", "0..1", "0.0.1/../../x", "٣.٠", "0.0.1\u{FE0F}", "1\u{301}.0",
            "0.0.1\u{20E3}",
        ])
    func aConfiguredReleaseThatIsNotOneIsRefusedBeforeAnyDownload(_ install: Install, release: String) async throws {
        var settings = settings
        install.configure(&settings, release: release)
        let runner = FakeRunner()
        let fetcher = FakeFetcher()
        let failed = try #require(await install.run(settings, runner: runner, fetcher: fetcher, checker: FakeChecker()))
        #expect(failed.kind == .refused && failed.exitStatus == nil)
        #expect(failed.reason == "'\(release)' is not a release such as 0.0.70.")
        #expect(fetcher.requests.isEmpty && runner.runs.isEmpty)
    }

    @Test(arguments: ["0.0.15", "0.0.41", "0.0.42", "0.0.9"])
    func aConnectorHostReleaseBeforeTheFirstWithItsProofIsRefusedBeforeAnyDownload(_ release: String) async throws {
        var settings = settings
        settings.connectorHostRelease = release
        let runner = FakeRunner()
        let fetcher = FakeFetcher()
        let failed = try #require(
            await Install.connectorHost.run(settings, runner: runner, fetcher: fetcher, checker: FakeChecker()))
        #expect(failed == .noInstallScript(.plugins, release))
        #expect(fetcher.requests.isEmpty && runner.runs.isEmpty)
    }

    @Test(arguments: [
        ("0.0.42", "0.0.43", true), ("0.0.43", "0.0.43", false), ("0.0.100", "0.0.43", false),
        ("0.0.043", "0.0.43", false), ("0.1", "0.0.43", false), ("0.0", "0.0.43", true), ("1.0.0", "0.9.99", false),
    ])
    func releasesCompareByNumber(_ a: String, _ b: String, before: Bool) {
        #expect(precedes(a, b) == before)
    }

    @Test(arguments: Install.allCases)
    func aReleaseWithoutAnInstallScriptIsRefusedAndNothingRuns(_ install: Install) async throws {
        var release = FakeRelease()
        release.answers[install.repository.installScript(release.version)] = .failure(.status(404, URL(filePath: "/")))
        let runner = FakeRunner()
        let failed = try #require(
            await install.run(settings, runner: runner, fetcher: FakeFetcher(release), checker: FakeChecker()))
        #expect(failed.kind == .refused && failed.stage == .downloading)
        #expect(
            failed.reason
                == "\(install.named) 0.0.137 has no install script an app can check, so nothing was installed.")
        #expect(runner.runs.isEmpty)
    }

    @Test(arguments: [
        "\(String(repeating: "a", count: 64))  marfa-0.0.137-darwin-arm64.tar.gz\n",
        "\(String(repeating: "a", count: 64))  marfa-0.0.137-install.sh.old\n",
        "\(sha256Hex(of: FakeRelease().script))  marfa-0.0.137-install.sh\n"
            + "\(sha256Hex(of: FakeRelease().script))  marfa-0.0.137-install.sh\n",
    ])
    func aChecksumFileThatDoesNotNameTheScriptOnceIsRefusedBeforeTheScriptIsFetched(_ checksums: String)
        async throws
    {
        var release = FakeRelease()
        release.answers["marfa-0.0.137-checksums.txt"] = .success(Data(checksums.utf8))
        let runner = FakeRunner()
        let fetcher = FakeFetcher(release)
        let failed = try #require(
            await Install.marfa.run(settings, runner: runner, fetcher: fetcher, checker: FakeChecker()))
        #expect(failed.kind == .refused && failed.reason.contains("has no install script an app can check"))
        #expect(!fetcher.fetched.map(\.lastPathComponent).contains("marfa-0.0.137-install.sh"))
        #expect(runner.runs.isEmpty)
    }

    @Test func theScriptsLineIsReadAsTheInstallScriptReadsIt() {
        let checksums = Data("\r\n  abc\tmarfa-1-install.sh  \r\nxyz marfa-1-install.sh.sig\nlonely\n".utf8)
        #expect(listedDigests(of: "marfa-1-install.sh", in: checksums) == ["abc"])
    }

    @Test(arguments: Install.allCases)
    func aChecksumFileOrScriptThatIsTooLargeIsNeverRun(_ install: Install) async throws {
        for file in [install.repository.checksums("0.0.137"), install.repository.installScript("0.0.137")] {
            var release = FakeRelease()
            release.answers[file] = .failure(.tooLarge)
            let runner = FakeRunner()
            let failed = try #require(
                await install.run(settings, runner: runner, fetcher: FakeFetcher(release), checker: FakeChecker()))
            #expect(failed.kind == .network && failed.reason == "too large", "\(file)")
            #expect(runner.runs.isEmpty)
        }
    }
}
#endif
