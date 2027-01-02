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
    ///
    /// Left at the default, `marfa-server` in ``home``, ``LocalMarfa`` also finds a Marfa that runs from another
    /// folder. With any other folder set, it looks in that folder alone.
    public var serverFolder: URL
    /// The install's name, which names its LaunchAgent `so.marfa.server.<name>` and its log.
    ///
    /// An install over kept data keeps the name that is there.
    public var name: String
    /// The port on this Mac's loopback address, or `nil` for the command line's choice: 8600, or the next free one.
    public var port: UInt16?
    /// Whether Marfa starts when the person logs in.
    public var autostart: Bool
    /// A Marfa release to install, such as `0.0.137`, or `nil` for the newest.
    ///
    /// An install refuses one that is not digits and dots, such as `v0.0.137`.
    public var release: String?
    /// A connector host release to install, such as `0.0.43`, or `nil` for the newest.
    ///
    /// ``LocalConnectorHost/checkRelease(progress:)`` refuses one that is not digits and dots, such as `v0.0.43`.
    public var connectorHostRelease: String?
    /// Whether Marfa's own install stops when the release's proof of origin cannot be fetched.
    ///
    /// Each install runs the install script the release itself carries, and checks what it downloads first:
    ///
    /// - Checked: the release's Sigstore proof that its repository's release workflow made it, the checksum file
    ///   against the proof, and the script against the checksum file or the proof. The script then checks the archive
    ///   against the same checksum file.
    /// - Trusted: Sigstore's public-good trust root, GitHub Actions as the identity provider, the repository's `v`
    ///   tags, its release workflow at the tag, and GitHub's answer to which release is the newest when none is set.
    ///   GitHub's download servers and the network are not trusted.
    ///
    /// A proof that does not hold, or that GitHub does not serve, always stops the install, as
    /// ``InstallFailure/Kind/proofFailed``, and so does one this version cannot check, as
    /// ``InstallFailure/Kind/proofOutdated``.
    ///
    /// A proof that cannot be fetched in up to three tries, for no connection, a time-out, a rate limit or a server
    /// error, stops it as ``InstallFailure/Kind/proofUnavailable``: the connector host's always, and Marfa's while this
    /// is on, the default.
    ///
    /// With it off, Marfa's install then runs the script as GitHub's servers gave it, with nothing to prove who made
    /// it, checked only against the release's own checksum file, and ``LocalMarfa/Progress/warning(_:)`` says so. The
    /// script's own check with the GitHub CLI or `cosign` adds nothing, since the unchecked script runs it.
    public var requireReleaseProof: Bool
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
        serverFolder = Self.defaultServerFolder(in: home)
        name = "marfa"
        port = nil
        autostart = true
        release = nil
        connectorHostRelease = nil
        requireReleaseProof = true
        connectorHostHome = nil
    }

    /// The `marfa` command line.
    public var marfa: URL { programs.appending(path: "marfa", directoryHint: .notDirectory) }

    /// The server's log; the command line keeps one earlier log beside it as `<name>.log.1`.
    ///
    /// A Marfa that ``LocalMarfa/status(showing:)`` finds can have another name, so show its ``FoundMarfa/log``.
    public var log: URL { log(of: name) }

    /// The server's private socket.
    public var socket: URL { Self.socket(in: serverFolder) }

    /// The link the connector host's installer makes to the connector host.
    public var connectorHost: URL {
        home.appending(path: ".local/bin/marfa-connector-host", directoryHint: .notDirectory)
    }

    static func socket(in folder: URL) -> URL {
        folder.appending(path: "data/control/marfa.sock", directoryHint: .notDirectory)
    }

    func log(of name: String) -> URL {
        home.appending(path: "Library/Logs/Marfa/\(name).log", directoryHint: .notDirectory)
    }

    var usesDefaultFolder: Bool { serverFolder.plainPath == Self.defaultServerFolder(in: home).plainPath }

    private static func defaultServerFolder(in home: URL) -> URL {
        home.appending(path: "marfa-server", directoryHint: .isDirectory)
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

    func hostEnvironment(_ extra: [String: String] = [:], path: String = systemPath) -> [String: String] {
        var host = extra
        if let connectorHostHome { host["MARFA_CONNECTOR_HOST_HOME"] = connectorHostHome.plainPath }
        return environment(host, path: path)
    }

    var launchAgents: URL { home.appending(path: "Library/LaunchAgents", directoryHint: .isDirectory) }
}
#endif
