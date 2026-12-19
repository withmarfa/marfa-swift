#if os(macOS)
import Foundation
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

    func checksumsDigest(_ release: FakeRelease) -> FileDigest {
        self == .marfa ? release.checksumsDigest : release.hostChecksumsDigest
    }

    func configure(_ settings: inout InstallConfiguration, release: String) {
        switch self {
        case .marfa: settings.release = release
        case .connectorHost: settings.connectorHostRelease = release
        }
    }

    // The failure, or `nil` once the install script ran and ended well.
    func run(
        _ settings: InstallConfiguration, runner: FakeRunner, fetcher: FakeFetcher, checker: FakeChecker,
        progress: Recorded<LocalMarfa.Progress> = .init()
    ) async -> InstallFailure? {
        do throws(InstallFailure) {
            switch self {
            case .marfa:
                try await LocalMarfa(configuration: settings, runner: runner, fetcher: fetcher, checker: checker)
                    .installPrograms { progress.add($0) }
            case .connectorHost:
                try await LocalConnectorHost(configuration: settings, runner: runner, fetcher: fetcher, checker: checker)
                    .install(link: URL(filePath: "/"))
            }
            return nil
        } catch {
            return error
        }
    }
}

private let refusal = "GitHub's proof of release 0.0.137's origin does not hold: it was not verified in full."

private let unfetched: [FetchFailure] = [
    .status(404, URL(filePath: "/proof")), .status(503, URL(filePath: "/proof")), .offline, .tooLarge,
]

@Suite(.timeLimit(.minutes(1)))
struct ReleaseProofTests {
    private let settings = configuration(URL(filePath: "/nowhere"))

    @Test(arguments: Install.allCases)
    func aReleaseThatVerifiesRunsItsScriptWithItsVersionAndTheProvenDigest(_ install: Install) async throws {
        let release = FakeRelease()
        let runner = FakeRunner()
        let failed = await install.run(
            settings, runner: runner, fetcher: FakeFetcher(release), checker: FakeChecker(release))
        #expect(failed == nil)
        let environment = try #require(runner.runs.first).environment
        #expect(environment[install.versionVariable] == "0.0.137")
        #expect(environment[install.digestVariable] == install.checksumsDigest(release).sha256)
        #expect(environment["MARFA_REQUIRE_PROOF"] == (install == .marfa ? "1" : nil))
    }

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

    @Test(arguments: Install.allCases, unfetched)
    func aProofThatCannotBeFetchedStopsTheInstallWhenRequired(_ install: Install, failure: FetchFailure)
        async throws
    {
        var release = FakeRelease()
        release.answers[install.repository.proof(release.version)] = .failure(failure)
        let runner = FakeRunner()
        let checker = FakeChecker()
        let failed = try #require(
            await install.run(settings, runner: runner, fetcher: FakeFetcher(release), checker: checker))
        #expect(failed.kind == .proofUnavailable && failed.stage == .downloading)
        if failure.cause == .status(404) {
            #expect(failed.reason == "\(install.named) 0.0.137 has no proof of who made it, so nothing was installed.")
        } else {
            #expect(failed.reason.hasSuffix(", so nothing was installed. \(failure.reason)"))
        }
        #expect(runner.runs.isEmpty && checker.checks.isEmpty)
    }

    @Test(arguments: Install.allCases, unfetched)
    func aProofThatCannotBeFetchedIsLeftToTheScriptWhenNotRequired(_ install: Install, failure: FetchFailure)
        async throws
    {
        var settings = settings
        settings.requireReleaseProof = false
        var release = FakeRelease()
        release.answers[install.repository.proof(release.version)] = .failure(failure)
        let runner = FakeRunner()
        let fetcher = FakeFetcher(release)
        let progress = Recorded<LocalMarfa.Progress>()
        let failed = await install.run(
            settings, runner: runner, fetcher: fetcher, checker: FakeChecker(), progress: progress)
        #expect(failed == nil)
        let environment = try #require(runner.runs.first).environment
        #expect(environment[install.versionVariable] == "0.0.137")
        #expect(environment[install.digestVariable] == nil && environment["MARFA_REQUIRE_PROOF"] == nil)
        switch install {
        case .marfa:
            let warnings = progress.all.compactMap { if case .warning(let text) = $0 { text } else { nil } }
            #expect(warnings.count == 1)
            #expect(
                warnings.first?.contains(
                    ", so the install script checks who made it, if this Mac has the GitHub CLI or cosign.") == true)
        case .connectorHost:
            #expect(!fetcher.downloaded.map(\.lastPathComponent).contains("checksums.txt"))
        }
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
        install.configure(&settings, release: "0.0.42")
        var release = FakeRelease()
        release.version = "0.0.42"
        let runner = FakeRunner()
        let fetcher = FakeFetcher(release)
        #expect(await install.run(settings, runner: runner, fetcher: fetcher, checker: FakeChecker(release)) == nil)
        #expect(fetcher.requests.allSatisfy { $0.limit != nil })
        #expect(runner.runs.first?.environment[install.versionVariable] == "0.0.42")
    }

    @Test(arguments: Install.allCases, [
        "REPO/releases", "REPO/releases/tag/latest", "REPO/releases/tag/v0.0.155-rc.1", "REPO/releases/tag/v",
        "/withmarfa/other/releases/tag/v0.0.155",
    ])
    func aLatestRedirectThatNamesNoReleaseRunsNothing(_ install: Install, path: String) async throws {
        let runner = FakeRunner()
        let destination = try #require(
            URL(string: "https://github.com" + path.replacing("REPO", with: install.repository.path)))
        let fetcher = FakeFetcher(newest: { _ in .success(destination) }) { FakeRelease().answer($0) }
        let failed = try #require(await install.run(settings, runner: runner, fetcher: fetcher, checker: FakeChecker()))
        #expect(failed.kind == .network && failed.stage == .downloading)
        #expect(fetcher.requests.count == 1 && runner.runs.isEmpty)
    }

    @Test(arguments: Install.allCases)
    func aNewestReleaseThatCannotBeAskedForRunsNothing(_ install: Install) async throws {
        let runner = FakeRunner()
        let fetcher = FakeFetcher(newest: { _ in .failure(.offline) }) { FakeRelease().answer($0) }
        let failed = try #require(await install.run(settings, runner: runner, fetcher: fetcher, checker: FakeChecker()))
        #expect(failed.kind == .network && failed.reason == "offline")
        #expect(runner.runs.isEmpty)
    }

    @Test(arguments: Install.allCases, ["", "0.0.x", "v0.0.1", ".0.1", "0.1.", "0..1", "0.0.1/../../x", "٣.٠"])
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

    @Test(arguments: Install.allCases)
    func eachFileIsFetchedWithinItsCap(_ install: Install) async throws {
        let fetcher = FakeFetcher()
        _ = await install.run(settings, runner: FakeRunner(), fetcher: fetcher, checker: FakeChecker())
        let caps = Dictionary(uniqueKeysWithValues: fetcher.requests.map { ($0.address.lastPathComponent, $0.limit) })
        #expect(
            caps == [
                "latest": nil,
                install.repository.checksums("0.0.137"): 64 * 1024,
                install.repository.installScript("0.0.137"): 1024 * 1024,
                install.repository.proof("0.0.137"): 4 * 1024 * 1024,
            ])
    }
}
#endif
