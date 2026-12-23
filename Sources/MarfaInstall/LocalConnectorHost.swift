#if os(macOS)
import Foundation
import Marfa

/// The connector host on this Mac: installs it with its own install script and runs its command line.
///
/// The host keeps its files in ``InstallConfiguration/connectorHostHome`` and runs as a LaunchAgent named for that
/// folder: `so.marfa.connector-host` for the default folder in the account's own home, and
/// `so.marfa.connector-host.<hash>` for any other, including one under a test ``InstallConfiguration/home``. Each
/// call runs a program and waits for it; canceling the task stops that program and every process it started.
public struct LocalConnectorHost: Sendable {
    /// A step of ``checkRelease(progress:)`` or ``install(_:link:arguments:progress:)``, reported as it begins.
    public enum Progress: Sendable, Hashable {
        /// Finding the release, then fetching and checking its install script.
        case downloading
        /// The script downloading, checking and linking the host, then the host starting.
        case installing
        /// A warning, such as that the release's proof could not be fetched.
        case warning(String)
    }

    var local: LocalMarfa

    public var configuration: InstallConfiguration { local.configuration }

    public init(configuration: InstallConfiguration = InstallConfiguration()) {
        local = LocalMarfa(configuration: configuration)
    }

    init(
        configuration: InstallConfiguration, runner: any ProgramRunner, fetcher: any FileFetcher,
        checker: any ProofChecker, proofDownload: ProofDownload = ProofDownload()
    ) {
        local = LocalMarfa(
            configuration: configuration, runner: runner, fetcher: fetcher, checker: checker,
            proofDownload: proofDownload)
    }

    /// Finds the newest release, or ``InstallConfiguration/connectorHostRelease``, downloads its install script and
    /// checks it, and installs nothing.
    ///
    /// Check first, and make the one-time link only once this returns. A release that is refused, or whose proof cannot
    /// be fetched while ``InstallConfiguration/requireReleaseProof`` is on, throws. With it off, a proof that cannot be
    /// fetched gives a release whose ``ConnectorHostRelease/isProved`` is false, and ``Progress/warning(_:)`` says so.
    public func checkRelease(progress: @escaping @Sendable (Progress) -> Void = { _ in }) async throws(InstallFailure)
        -> ConnectorHostRelease
    {
        progress(.downloading)
        let release = try await local.release(of: .plugins, configured: configuration.connectorHostRelease)
        let script = try await local.installScript(of: release, from: .plugins)
        guard let bundle = try await local.proof(of: release, from: .plugins, warn: { progress(.warning($0)) }) else {
            return ConnectorHostRelease(version: release, script: script, checksumsSHA256: nil)
        }
        let checksumsName = ReleaseRepository.plugins.checksums(release)
        let checksums = try await local.download(
            checksumsName, of: release, from: .plugins, limit: local.limits.checksumBytes)
        let proven = FileDigest(name: checksumsName, of: checksums)
        let files = try local.provenFiles(bundle, of: release, from: .plugins, covering: proven)
        guard files.contains(FileDigest(name: ReleaseRepository.plugins.installScript(release), of: script)) else {
            throw .scriptMismatch(.plugins, release, against: "the proof")
        }
        return ConnectorHostRelease(version: release, script: script, checksumsSHA256: proven.sha256)
    }

    /// Runs the install script `release` holds, links the host to a Marfa with `link`, and starts its service.
    ///
    /// `link` is the one-time link from `MarfaAPI`'s `createConnectorHost` or `marfa hosts add`, which works once, for 15
    /// minutes. `arguments` go to the host's `install` after the link, such as `--no-service`. The script names a
    /// failure before it spends the link.
    ///
    /// A release that is not proved is refused as ``InstallFailure/Kind/proofUnavailable`` while
    /// ``InstallConfiguration/requireReleaseProof`` is on. With it off, the script as published installs nothing unless
    /// this Mac has the GitHub CLI or `cosign` to fetch and check the proof itself.
    public func install(
        _ release: ConnectorHostRelease, link: URL, arguments: [String] = [],
        progress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async throws(InstallFailure) {
        guard release.isProved || !configuration.requireReleaseProof else {
            throw InstallFailure(
                stage: .installing, kind: .proofUnavailable,
                reason: "Connector host release \(release.version) was checked without its proof of who made it, so "
                    + "nothing was installed.")
        }
        var environment = ["MARFA_CONNECTOR_HOST_VERSION": release.version]
        environment["MARFA_CONNECTOR_HOST_CHECKSUMS_SHA256"] = release.checksumsSHA256
        let folder = try local.privateFolder(.installing)
        let file = try local.write(release.script, named: "install.sh", in: folder, .installing)
        progress(.installing)
        let ran = try await local.run(
            ProgramRun(
                executable: URL(filePath: "/bin/sh"), arguments: [file.plainPath, link.absoluteString] + arguments,
                environment: configuration.hostEnvironment(environment, path: InstallConfiguration.scriptPath),
                timeLimit: local.limits.script),
            stage: .installing)
        withExtendedLifetime(folder) {}
        if let failure = InstallFailure.of(
            ran, stage: .installing, program: "The connector host's install script", refusal: Self.refusal)
        {
            throw failure
        }
    }

    /// How the host is, or `nil` when it is not installed.
    public func status() async throws(InstallFailure) -> ConnectorHostStatus? {
        guard installed else { return nil }
        let ran = try await host(["status", "--json"], stage: .status)
        return try decode(ran, stage: .status, what: "marfa-connector-host status")
    }

    /// The release installed and the newest, without installing anything.
    public func checkForUpdate() async throws(InstallFailure) -> ConnectorHostUpdate {
        let ran = try await host(["update", "--check", "--json"], stage: .connectorHostUpdate)
        return try decode(ran, stage: .connectorHostUpdate, what: "marfa-connector-host update --check")
    }

    /// Installs a newer release beside the one running, which the service starts once the running copy exits.
    public func update() async throws(InstallFailure) {
        _ = try await host(["update"], stage: .connectorHostUpdate)
    }

    /// Turns the host's daily check for a newer release on or off. ``update()`` works either way.
    public func setDailyUpdates(_ on: Bool) async throws(InstallFailure) {
        _ = try await host(["updates", on ? "on" : "off"], stage: .connectorHostSettings)
    }

    /// Stops the service and deletes the host's files and link.
    ///
    /// The host stays listed in its Marfa: remove it there too, with `MarfaAPI`'s `deleteConnectorHost`. Nothing
    /// happens when the host is not installed.
    public func remove() async throws(InstallFailure) {
        guard installed else { return }
        _ = try await host(["uninstall", "--yes"], stage: .removing)
    }

    private var installed: Bool {
        FileManager.default.fileExists(atPath: configuration.connectorHost.plainPath)
    }

    private func host(_ arguments: [String], stage: InstallFailure.Stage) async throws(InstallFailure) -> ProgramResult
    {
        let ran = try await local.run(
            ProgramRun(
                executable: configuration.connectorHost, arguments: arguments,
                environment: configuration.hostEnvironment(), timeLimit: local.limits.command),
            stage: stage)
        if let failure = InstallFailure.of(ran, stage: stage, program: "marfa-connector-host", refusal: Self.refusal) {
            throw failure
        }
        return ran
    }

    private static func refusal(_ ran: ProgramResult) -> Refusal {
        Refusal.plain(ran, prefix: "marfa-connector-host: ")
    }
}
#endif
