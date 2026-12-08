#if os(macOS)
import Foundation

/// The connector host on this Mac: installs it with its own install script and runs its command line.
///
/// The host runs as the LaunchAgent `so.marfa.connector-host`, keeps its files in
/// ``InstallConfiguration/connectorHostHome``, and is reached through the link at
/// ``InstallConfiguration/connectorHost``. Each call runs a program and waits for it; canceling the task stops that
/// program and every process it started.
public struct LocalConnectorHost: Sendable {
    /// A step of ``install(link:arguments:progress:)``, reported as it begins.
    public enum Progress: Sendable, Hashable {
        /// Fetching the install script.
        case downloading
        /// The script downloading, checking and linking the host, then the host starting.
        case installing
        /// A warning the script or the host gave, without its `Warning: `.
        case warning(String)
    }

    var local: LocalMarfa

    public var configuration: InstallConfiguration { local.configuration }

    public init(configuration: InstallConfiguration = InstallConfiguration()) {
        local = LocalMarfa(configuration: configuration)
    }

    init(configuration: InstallConfiguration, runner: any ProgramRunner, fetcher: any ScriptFetcher) {
        local = LocalMarfa(configuration: configuration, runner: runner, fetcher: fetcher)
    }

    /// Installs the newest release, links it to a Marfa with `link`, and starts its service.
    ///
    /// `link` is the one-time link from `MarfaAPI`'s `createConnectorHost` or `marfa hosts add`, which works once, for 15
    /// minutes. `arguments` go to the host's `install` after the link, such as `--no-service`. The script names a
    /// failure before it spends the link.
    public func install(
        link: URL, arguments: [String] = [], progress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async throws(InstallFailure) {
        progress(.downloading)
        let script = try await local.fetchScript(configuration.hostInstallScript)
        let folder = try local.privateFolder(.downloading)
        let file = try local.write(script, named: "install-host.sh", in: folder)
        progress(.installing)
        let ran = try await local.run(
            ProgramRun(
                executable: URL(filePath: "/bin/sh"), arguments: [file.plainPath, link.absoluteString] + arguments,
                environment: configuration.hostEnvironment(path: InstallConfiguration.scriptPath),
                timeLimit: local.limits.script),
            stage: .installing,
            line: { line in
                if let warning = warnings(in: [line]).first { progress(.warning(warning)) }
            })
        withExtendedLifetime(folder) {}
        for warning in warnings(in: ran.errors) { progress(.warning(warning)) }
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
