#if os(macOS)
import Foundation
import Marfa
import MarfaTestSupport
import Testing

@testable import MarfaInstall

// Proofs the releases published: Marfa 0.0.121's of its checksum file, and the connector host 0.0.43's of its files.
private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Fixtures")

private func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: fixtures.appending(path: name))
}

@Suite(.timeLimit(.minutes(1)))
struct CoreReleaseProofTests {
    @Test func aMarfaReleasesProofNamesItsChecksumFileAndArchives() throws {
        let checksums = FileDigest(name: "marfa-0.0.121-checksums.txt", of: try fixture("marfa-0.0.121-checksums.txt"))
        let files = try CoreReleaseProof().provenFiles(
            .marfa, release: "0.0.121", bundle: try fixture("marfa-0.0.121-checksums.txt.sigstore.json"),
            covering: checksums)
        #expect(checksums.sha256 == "a00d495f0b3b64c637f5f7c908c2d979fa4e1909dfc4bf6013919bb671b509a0")
        #expect(files.contains(checksums))
        #expect(
            files.contains(
                FileDigest(
                    name: "marfa-0.0.121-darwin-arm64.tar.gz",
                    sha256: "91f5bf4d9905c7866191dc8f6213b28d510023f0bf51c287576dad1212683a54")))
    }

    @Test func theConnectorHostsProofNamesItsChecksumFile() throws {
        let checksums = FileDigest(name: "checksums.txt", of: try fixture("plugins-0.0.43-checksums.txt"))
        let files = try CoreReleaseProof().provenFiles(
            .plugins, release: "0.0.43", bundle: try fixture("plugins-0.0.43-attestation.sigstore.json"),
            covering: checksums)
        #expect(files.contains(checksums))
    }

    @Test(arguments: [
        (ReleaseRepository.marfa, "0.0.121", "marfa-0.0.121-checksums.txt", String(repeating: "0", count: 64)),
        (
            .marfa, "0.0.122", "marfa-0.0.121-checksums.txt",
            "a00d495f0b3b64c637f5f7c908c2d979fa4e1909dfc4bf6013919bb671b509a0"
        ),
        (
            .plugins, "0.0.121", "marfa-0.0.121-checksums.txt",
            "a00d495f0b3b64c637f5f7c908c2d979fa4e1909dfc4bf6013919bb671b509a0"
        ),
    ])
    func aProofIsRefusedForAnotherFileReleaseOrRepository(
        _ repository: ReleaseRepository, release: String, name: String, sha256: String
    ) throws {
        let bundle = try fixture("marfa-0.0.121-checksums.txt.sigstore.json")
        #expect(throws: ProofRefusal.self) {
            try CoreReleaseProof().provenFiles(
                repository, release: release, bundle: bundle, covering: FileDigest(name: name, sha256: sha256))
        }
    }

    @Test(arguments: [ReleaseRepository.marfa, .plugins], ["empty", "twice", "array"])
    func aProofThatIsNotOneBundleIsRefused(_ repository: ReleaseRepository, body: String) throws {
        let (release, checksums, proof) =
            repository == .marfa
            ? ("0.0.121", "marfa-0.0.121-checksums.txt", "marfa-0.0.121-checksums.txt.sigstore.json")
            : ("0.0.43", "plugins-0.0.43-checksums.txt", "plugins-0.0.43-attestation.sigstore.json")
        let real = try fixture(proof)
        let bundle =
            switch body {
            case "empty": Data()
            case "twice": real + real
            default: Data("[".utf8) + real + Data("]".utf8)
            }
        let covering = FileDigest(name: repository.checksums(release), of: try fixture(checksums))
        #expect(throws: ProofRefusal.self) {
            try CoreReleaseProof().provenFiles(repository, release: release, bundle: bundle, covering: covering)
        }
    }

    @Test func aChecksumFileChangedToListAScriptFailsTheRealProofAndNothingRuns() async throws {
        var release = FakeRelease()
        release.version = "0.0.121"
        let checksums = try fixture("marfa-0.0.121-checksums.txt")
        release.answers["marfa-0.0.121-checksums.txt"] = .success(
            checksums + Data("\(sha256Hex(of: release.script))  marfa-0.0.121-install.sh\n".utf8))
        release.answers["marfa-0.0.121-checksums.txt.sigstore.json"] = .success(
            try fixture("marfa-0.0.121-checksums.txt.sigstore.json"))
        var settings = configuration(URL(filePath: "/nowhere"))
        settings.release = "0.0.121"
        settings.requireReleaseProof = false
        let runner = FakeRunner()
        let failed = await #expect(throws: InstallFailure.self) {
            try await LocalMarfa(
                configuration: settings, runner: runner, fetcher: FakeFetcher(release), checker: CoreReleaseProof()
            ).installPrograms()
        }
        #expect(failed?.kind == .proofFailed && failed?.reason.hasSuffix(" Nothing was installed.") == true)
        #expect(runner.runs.isEmpty)
    }

    @Test(arguments: [true, false])
    func aProofThatNamesAnUnknownLogAsksForANewerAppAndNothingRuns(required: Bool) async throws {
        var release = FakeRelease()
        release.version = "0.0.121"
        release.answers["marfa-0.0.121-checksums.txt"] = .success(try fixture("marfa-0.0.121-checksums.txt"))
        release.answers["marfa-0.0.121-checksums.txt.sigstore.json"] = .success(
            try namingAnUnknownLog(fixture("marfa-0.0.121-checksums.txt.sigstore.json")))
        // The script must match the checksum file, or the install stops before it reads the proof.
        let listed = try fixture("marfa-0.0.121-checksums.txt")
        release.answers["marfa-0.0.121-checksums.txt"] = .success(
            listed + Data("\(sha256Hex(of: release.script))  marfa-0.0.121-install.sh\n".utf8))
        var settings = configuration(URL(filePath: "/nowhere"))
        settings.release = "0.0.121"
        settings.requireReleaseProof = required
        let runner = FakeRunner()
        let failed = await #expect(throws: InstallFailure.self) {
            try await LocalMarfa(
                configuration: settings, runner: runner, fetcher: FakeFetcher(release), checker: CoreReleaseProof()
            ).installPrograms()
        }
        #expect(failed?.kind == .proofOutdated && failed?.stage == .downloading)
        #expect(
            failed?.reason
                == "This version cannot tell whether the proof of release 0.0.121's origin holds: it names a "
                + "transparency log this version does not know. A newer version may be able to check it. Nothing was "
                + "installed.")
        #expect(runner.runs.isEmpty)
    }

    @Test func theRealConnectorHostInstallerRunsWithTheChecksumsItsRealProofNames() async throws {
        var release = FakeRelease()
        release.version = "0.0.43"
        let checksums = try fixture("plugins-0.0.43-checksums.txt")
        release.hostScript = try fixture("plugins-0.0.43-install-host.sh")
        release.answers["checksums.txt"] = .success(checksums)
        release.answers["attestation.sigstore.json"] = .success(try fixture("plugins-0.0.43-attestation.sigstore.json"))
        var settings = configuration(URL(filePath: "/nowhere"))
        settings.connectorHostRelease = "0.0.43"
        let runner = FakeRunner()
        try await LocalConnectorHost(
            configuration: settings, runner: runner, fetcher: FakeFetcher(release), checker: CoreReleaseProof()
        ).checkAndInstall()
        let environment = try #require(runner.runs.first?.environment)
        #expect(environment["MARFA_CONNECTOR_HOST_VERSION"] == "0.0.43")
        #expect(environment["MARFA_CONNECTOR_HOST_CHECKSUMS_SHA256"] == sha256Hex(of: checksums))
    }

    @Test func aConnectorHostScriptTheRealProofDoesNotNameIsRefusedAndNothingRuns() async throws {
        var release = FakeRelease()
        release.version = "0.0.43"
        release.answers["checksums.txt"] = .success(try fixture("plugins-0.0.43-checksums.txt"))
        release.answers["attestation.sigstore.json"] = .success(try fixture("plugins-0.0.43-attestation.sigstore.json"))
        var settings = configuration(URL(filePath: "/nowhere"))
        settings.connectorHostRelease = "0.0.43"
        let runner = FakeRunner()
        let failed = await #expect(throws: InstallFailure.self) {
            try await LocalConnectorHost(
                configuration: settings, runner: runner, fetcher: FakeFetcher(release), checker: CoreReleaseProof()
            ).checkAndInstall()
        }
        #expect(failed?.kind == .proofFailed)
        #expect(
            failed?.reason.hasPrefix("install-host.sh does not match the proof of connector host release 0.0.43")
                == true)
        #expect(runner.runs.isEmpty)
    }
}
#endif
