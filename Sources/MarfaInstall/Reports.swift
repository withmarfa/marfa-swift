#if os(macOS)
import Foundation

/// What `marfa server install --json` reports once the server runs and answers.
public struct InstallReport: Sendable, Hashable, Decodable {
    /// Whether this run wrote a different `marfa.env`, `.env` or `compose.yaml`.
    public let changed: Bool
    public let dir: String
    public let name: String
    /// The release the server is on.
    public let release: String
    /// `native`, or `docker`.
    public let runtime: String
    /// The address people sign in at, `http://localhost:<port>` for an install that only this Mac reaches.
    public let address: URL
    /// This Mac's host name, without its domain.
    public let host: String?
    public let port: Int
    public let localAddress: URL
    /// `local`, `tailscale`, `cloudflare` or `proxy`.
    public let access: String
    /// Whether the person must keep a copy of `marfa.env` outside the server's folder: it holds the only copy of the
    /// secrets the data needs.
    public let keepSettingsFile: Bool
    /// `managed`, or `external` when something else writes `marfa.env`.
    public let settings: String
    /// Whether the server starts at login.
    public let autostart: Bool
    public let autostartError: String?
    public let backups: Backups?
    /// Whether the instance has an owner.
    public let claimed: Bool
    /// The one-time link that claims the instance, for
    /// `Authorization.signIn(throughSetupLink:presentingFrom:prefersEphemeralWebBrowserSession:)`; `nil` once it has an
    /// owner.
    public let setupURL: URL?
    /// When ``setupURL`` stops working, five minutes after it was made.
    public let setupExpiresAt: Date?
    /// A sign-in address the server already held and this run left in place.
    public let signInAddressLeft: String?

    enum CodingKeys: String, CodingKey {
        case changed, dir, name, release, runtime, address, host, port, access, settings, autostart, backups, claimed
        case localAddress = "local_address"
        case keepSettingsFile = "keep_settings_file"
        case autostartError = "autostart_error"
        case setupURL = "setup_url"
        case setupExpiresAt = "setup_expires_at"
        case signInAddressLeft = "sign_in_address_left"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        changed = try values.decodeIfPresent(Bool.self, forKey: .changed) ?? false
        dir = try values.decode(String.self, forKey: .dir)
        name = try values.decode(String.self, forKey: .name)
        release = try values.decode(String.self, forKey: .release)
        runtime = try values.decodeIfPresent(String.self, forKey: .runtime) ?? "native"
        address = try values.decode(URL.self, forKey: .address)
        host = try values.decodeIfPresent(String.self, forKey: .host)
        port = try values.decode(Int.self, forKey: .port)
        localAddress = try values.decode(URL.self, forKey: .localAddress)
        access = try values.decode(String.self, forKey: .access)
        keepSettingsFile = try values.decodeIfPresent(Bool.self, forKey: .keepSettingsFile) ?? false
        settings = try values.decodeIfPresent(String.self, forKey: .settings) ?? "managed"
        autostart = try values.decode(Bool.self, forKey: .autostart)
        autostartError = try values.decodeIfPresent(String.self, forKey: .autostartError)
        backups = try values.decodeIfPresent(Backups.self, forKey: .backups)
        claimed = try values.decode(Bool.self, forKey: .claimed)
        setupURL = try values.decodeIfPresent(URL.self, forKey: .setupURL)
        setupExpiresAt = try values.decodeIfPresent(String.self, forKey: .setupExpiresAt).flatMap(instant)
        signInAddressLeft = try values.decodeIfPresent(String.self, forKey: .signInAddressLeft)
    }
}

/// What the server says about its backups.
public struct Backups: Sendable, Hashable, Decodable {
    /// `ok`, `off` or `failing`.
    public let status: String
    /// Why backups are off, such as `no_backup_destination`.
    public let reason: String?
    /// The sentence the command line shows a person when backups are off or failing.
    public let say: String?
}

/// A one-time link that claims an instance with no owner.
public struct SetupLink: Sendable, Hashable, Decodable {
    public let url: URL
    /// When the link stops working.
    public let expiresAt: Date?

    enum CodingKeys: String, CodingKey {
        case url
        case expiresAt = "expires_at"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        url = try values.decode(URL.self, forKey: .url)
        expiresAt = try values.decodeIfPresent(String.self, forKey: .expiresAt).flatMap(instant)
    }
}

/// What `marfa server status --json` reports about an install.
public struct ServerStatus: Sendable, Hashable, Decodable {
    /// How the server answered `GET /health`.
    public struct Health: Sendable, Hashable, Decodable {
        /// The HTTP status of the answer.
        public let http: Int
        /// `ok`, `degraded` or `down`.
        public let status: String?
        /// What is at fault, such as `disk degraded`.
        public let problems: [String]
    }

    public let dir: String
    public let name: String
    public let runtime: String
    /// The release the install is on, `nil` when it cannot be told.
    public let release: String?
    /// The release the running server reports, `nil` when it does not answer.
    public let runningRelease: String?
    /// The service, such as `the launchd agent so.marfa.server.marfa`.
    public let service: String?
    /// Whether launchd says the server runs.
    public let running: Bool
    /// Whether the running server answered `GET /health` within three seconds.
    public let answering: Bool
    /// Whether that answer was `200` with the status `ok`.
    public let healthy: Bool
    public let health: Health?
    public let backups: Backups?
    /// Whether the instance has an owner, `nil` when the server does not answer.
    public let claimed: Bool?
    public let address: String
    public let port: Int
    public let access: String
    /// `on`, `off`, `installed, not loaded`, or a sentence starting `missing:`.
    public let autostart: String
    /// The end of the server's log when it does not answer, else empty.
    public let log: String

    enum CodingKeys: String, CodingKey {
        case dir, name, runtime, release, service, running, answering, healthy, health, backups, claimed, address,
            port, access, autostart, log
        case runningRelease = "running_release"
    }
}

/// What `marfa server upgrade --json` reports.
public struct UpgradeReport: Sendable, Hashable, Decodable {
    /// The release the install was on, `nil` when it could not be told.
    public let from: String?
    /// The release it is on now.
    public let release: String
    /// Whether the install moved.
    public let changed: Bool
}

/// What `marfa-connector-host status --json` reports.
public struct ConnectorHostStatus: Sendable, Hashable, Decodable {
    /// The host's service.
    public struct Service: Sendable, Hashable, Decodable {
        public let installed: Bool
        /// The service's file, such as the LaunchAgent's.
        public let file: String?
    }

    /// Whether the host is linked to a Marfa.
    public let linked: Bool
    /// The host's name in its Marfa.
    public let name: String?
    public let id: String?
    /// The address of the Marfa it is linked to.
    public let origin: String?
    /// The release it runs.
    public let release: String?
    /// The folder it keeps its files in.
    public let files: String?
    /// Whether it checks daily for a newer release.
    public let dailyUpdates: Bool
    /// `nil` where the host has no service it can install.
    public let service: Service?
    public let running: Bool
    public let pid: Int?
    /// When it last asked its Marfa what to run.
    public let polledAt: Date?
    /// Why its last request to its Marfa failed.
    public let pollError: String?
    /// Whether the host looks after the Apple bridge, as releases from 0.0.72 do.
    public let managesBridge: Bool
    /// The Apple bridge on this Mac, or `nil` when there is none or ``managesBridge`` is `false`.
    public let bridge: BridgeStatus?

    enum CodingKeys: String, CodingKey {
        case linked, name, id, origin, release, files, service, running, pid, bridge
        case dailyUpdates = "daily_updates"
        case polledAt = "polled_at"
        case pollError = "poll_error"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        linked = try values.decodeIfPresent(Bool.self, forKey: .linked) ?? false
        name = try values.decodeIfPresent(String.self, forKey: .name)
        id = try values.decodeIfPresent(String.self, forKey: .id)
        origin = try values.decodeIfPresent(String.self, forKey: .origin)
        release = try values.decodeIfPresent(String.self, forKey: .release)
        files = try values.decodeIfPresent(String.self, forKey: .files)
        dailyUpdates = try values.decodeIfPresent(Bool.self, forKey: .dailyUpdates) ?? false
        service = try values.decodeIfPresent(Service.self, forKey: .service)
        running = try values.decodeIfPresent(Bool.self, forKey: .running) ?? false
        pid = try values.decodeIfPresent(Int.self, forKey: .pid)
        polledAt = try values.decodeIfPresent(String.self, forKey: .polledAt).flatMap(instant)
        pollError = try values.decodeIfPresent(String.self, forKey: .pollError)
        managesBridge = values.contains(.bridge)
        bridge = try values.decodeIfPresent(BridgeStatus.self, forKey: .bridge)
    }
}

/// The Apple bridge on this Mac, as `marfa-connector-host status --json` reports it.
public struct BridgeStatus: Sendable, Hashable, Decodable {
    /// The version installed, `nil` when the copy names none.
    public let version: String?
    /// The installed app.
    public let path: String
    /// Whether WithMarfa signed it, `nil` when that could not be checked.
    ///
    /// The host leaves a bridge that WithMarfa did not sign alone.
    public let isSignedByWithMarfa: Bool?
    /// What the bridge says of its service: `on`, `off`, `turnedOffInLoginItems`, `anotherProgram` or a later word, and
    /// `nil` for version 0.0.7 and earlier.
    public let service: String?
    /// Whether it runs, `nil` when that could not be told.
    public let running: Bool?
    /// The newest release when the host last looked.
    public let newest: String?
    /// Why its latest update did not go through.
    public let updateError: String?

    enum CodingKeys: String, CodingKey {
        case version, path, service, running, newest
        case isSignedByWithMarfa = "signed_by_withmarfa"
        case updateError = "update_error"
    }
}

/// What ``LocalConnectorHost/installBridge(progress:)`` did.
public struct BridgeInstallReport: Sendable, Hashable, Decodable {
    /// The version installed now, which can be newer than ``newest``.
    public let release: String
    /// The newest release published.
    public let newest: String
    /// Whether the installed version changed.
    public let updated: Bool
}

/// What `marfa-connector-host update --check --json` reports.
public struct ConnectorHostUpdate: Sendable, Hashable, Decodable {
    /// The release installed, `nil` for a copy that is not an installed release.
    public let release: String?
    /// The newest release published.
    public let newest: String
    /// Whether ``newest`` is newer than ``release``.
    public let available: Bool
}

/// What ``LocalMarfa/remove(_:)`` did with the programs it may delete, `marfa-server` and `cloudflared`, and the programs
/// `marfa server run` kept for the install.
public struct RemoveReport: Sendable, Hashable {
    /// The folder that keeps the data and the settings.
    ///
    /// An install with ``InstallConfiguration/serverFolder`` set to it goes on with the same Marfa.
    public let keptFolder: URL
    /// The programs deleted from ``InstallConfiguration/programs``, then the install's kept programs such as
    /// `.marfa-server.ran.marfa`.
    public let deleted: [String]
    /// The programs kept because another install may run from them.
    public let kept: [String]
    /// The LaunchAgents of those other installs, such as `so.marfa.server.work`, including any that could not be read;
    /// or the path of `Library/LaunchAgents` when that folder could not be listed.
    public let keptFor: [String]
}

private func instant(_ text: String) -> Date? {
    (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
        ?? (try? Date.ISO8601FormatStyle().parse(text))
}
#endif
