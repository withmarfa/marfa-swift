#if os(macOS)
import Darwin
import Foundation

/// Where Marfa and the connector host go on this Mac, and how Marfa runs there.
///
/// The defaults are the ones Marfa's own scripts and command line use. A test or a Debug build sets its own folders,
/// name and port, so it never touches a Marfa the person runs.
public struct InstallConfiguration: Sendable, Hashable {
    /// The home folder the programs run with, as `HOME`: the command line writes the log and the LaunchAgent under it,
    /// and the connector host links itself into its `.local/bin`.
    public var home: URL
    /// The folder `install.sh` puts `marfa`, `marfa-server` and `cloudflared` in, as `MARFA_INSTALL_DIR`.
    public var programs: URL
    /// The folder the server keeps its settings and data in, as `--dir`.
    ///
    /// Its private socket, `data/control/marfa.sock` inside it, must be at most 100 characters.
    public var serverFolder: URL
    /// The install's name, which names its LaunchAgent `so.marfa.server.<name>` and its log.
    public var name: String
    /// The port on this Mac's loopback address, or `nil` for the command line's choice: 8600, or the next free one.
    public var port: UInt16?
    /// Whether Marfa starts when the person logs in.
    public var autostart: Bool
    /// A release to install, such as `0.0.137`, as `MARFA_VERSION`, or `nil` for the newest.
    public var release: String?
    /// Whether `install.sh` refuses a release whose maker it cannot check, as `MARFA_REQUIRE_PROOF`.
    ///
    /// The check needs the GitHub CLI, signed in, or `cosign`, from Homebrew or the system. Without this, a Mac with
    /// neither installs on the checksum alone and ``LocalMarfa/Progress/warning(_:)`` says so.
    public var requireReleaseProof: Bool
    /// Where `install.sh` is fetched from.
    public var installScript: URL
    /// Where the connector host's installer, `host/install.sh` on withmarfa/plugins' default branch, is fetched from.
    public var hostInstallScript: URL
    /// The connector host's folder, as `MARFA_CONNECTOR_HOST_HOME`, or `nil` for the host's own default,
    /// `Library/Application Support/Marfa/Connector Host` in ``home``.
    public var connectorHostHome: URL?

    /// The defaults, in the home folder of the account the app runs as, even when the app is sandboxed.
    public init() {
        self.init(home: Self.accountHome)
    }

    /// The defaults, under `home`.
    public init(home: URL) {
        self.home = home
        programs = home.appending(path: ".local/bin", directoryHint: .isDirectory)
        serverFolder = home.appending(path: "marfa-server", directoryHint: .isDirectory)
        name = "marfa"
        port = nil
        autostart = true
        release = nil
        requireReleaseProof = false
        installScript = Self.https("raw.githubusercontent.com", "/withmarfa/marfa/main/scripts/install.sh")
        hostInstallScript = Self.https("raw.githubusercontent.com", "/withmarfa/plugins/main/host/install.sh")
        connectorHostHome = nil
    }

    /// The `marfa` command line.
    public var marfa: URL { programs.appending(path: "marfa", directoryHint: .notDirectory) }

    /// The server's log; the command line keeps one earlier log beside it as `<name>.log.1`.
    public var log: URL {
        home.appending(path: "Library/Logs/Marfa/\(name).log", directoryHint: .notDirectory)
    }

    /// The server's private socket.
    public var socket: URL {
        serverFolder.appending(path: "data/control/marfa.sock", directoryHint: .notDirectory)
    }

    /// The link the connector host's installer makes to the connector host.
    public var connectorHost: URL {
        home.appending(path: ".local/bin/marfa-connector-host", directoryHint: .notDirectory)
    }

    private static func https(_ host: String, _ path: String) -> URL {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = host
        parts.path = path
        return parts.url ?? URL(filePath: path)
    }

    // `FileManager`'s home is the container in a sandboxed app, and `HOME` is whatever launched it.
    private static var accountHome: URL {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            return URL(filePath: String(cString: directory), directoryHint: .isDirectory)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    static let systemPath = "/usr/bin:/bin:/usr/sbin:/sbin"
    // Both installers check who made a release with `gh` or `cosign`, which Homebrew puts in these folders.
    static let scriptPath = systemPath + ":/opt/homebrew/bin:/usr/local/bin"

    func environment(_ extra: [String: String] = [:], path: String = systemPath) -> [String: String] {
        var environment = ["PATH": path, "HOME": home.plainPath]
        environment.merge(extra) { $1 }
        return environment
    }

    func hostEnvironment(path: String = systemPath) -> [String: String] {
        environment(connectorHostHome.map { ["MARFA_CONNECTOR_HOST_HOME": $0.plainPath] } ?? [:], path: path)
    }

    var launchAgents: URL { home.appending(path: "Library/LaunchAgents", directoryHint: .isDirectory) }
}
#endif
