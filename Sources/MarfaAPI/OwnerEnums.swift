import Foundation

/// What kind of concern an attention item reports.
public enum AttentionKind: Sendable, Hashable {
    case health
    case job
    case connector
    case folder
    case key
    case webhook
    case backup
    case setting
    case clock
    case fault
    case unavailable
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "health": self = .health
        case "job": self = .job
        case "connector": self = .connector
        case "folder": self = .folder
        case "key": self = .key
        case "webhook": self = .webhook
        case "backup": self = .backup
        case "setting": self = .setting
        case "clock": self = .clock
        case "fault": self = .fault
        case "unavailable": self = .unavailable
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .health: "health"
        case .job: "job"
        case .connector: "connector"
        case .folder: "folder"
        case .key: "key"
        case .webhook: "webhook"
        case .backup: "backup"
        case .setting: "setting"
        case .clock: "clock"
        case .fault: "fault"
        case .unavailable: "unavailable"
        case .other(let name): name
        }
    }
}

/// How a housekeeping run ended.
public enum JobOutcome: Sendable, Hashable {
    case succeeded
    case failed
    case held
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "succeeded": self = .succeeded
        case "failed": self = .failed
        case "held": self = .held
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .succeeded: "succeeded"
        case .failed: "failed"
        case .held: "held"
        case .other(let name): name
        }
    }
}

/// How the server moves to a newer release.
public enum UpdateMethod: Sendable, Hashable {
    case server
    case manual
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "server": self = .server
        case "manual": self = .manual
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .server: "server"
        case .manual: "manual"
        case .other(let name): name
        }
    }
}

/// Where a running update is.
public enum UpdateState: Sendable, Hashable {
    case idle
    case fetching
    case checking
    case swapping
    case restarting
    case settling
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "idle": self = .idle
        case "fetching": self = .fetching
        case "checking": self = .checking
        case "swapping": self = .swapping
        case "restarting": self = .restarting
        case "settling": self = .settling
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .idle: "idle"
        case .fetching: "fetching"
        case .checking: "checking"
        case .swapping: "swapping"
        case .restarting: "restarting"
        case .settling: "settling"
        case .other(let name): name
        }
    }
}

/// How the last update ended.
public enum UpdateOutcome: Sendable, Hashable {
    case succeeded
    case failed
    case rolledBack
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "succeeded": self = .succeeded
        case "failed": self = .failed
        case "rolled_back": self = .rolledBack
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .succeeded: "succeeded"
        case .failed: "failed"
        case .rolledBack: "rolled_back"
        case .other(let name): name
        }
    }
}

/// What a blob store is.
public enum BlobStoreKind: Sendable, Hashable {
    case disk
    case folder
    case s3
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "disk": self = .disk
        case "folder": self = .folder
        case "s3": self = .s3
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .disk: "disk"
        case .folder: "folder"
        case .s3: "s3"
        case .other(let name): name
        }
    }
}

/// Where the link to Marfa Cloud stands.
public enum CloudLinkState: Sendable, Hashable {
    case notLinked
    case linking
    case linked
    case failed
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "not_linked": self = .notLinked
        case "linking": self = .linking
        case "linked": self = .linked
        case "failed": self = .failed
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .notLinked: "not_linked"
        case .linking: "linking"
        case .linked: "linked"
        case .failed: "failed"
        case .other(let name): name
        }
    }
}

/// Whether the link's connection to Marfa Cloud is up.
public enum CloudConnectorState: Sendable, Hashable {
    case stopped
    case starting
    case connected
    case reconnecting
    case failed
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "stopped": self = .stopped
        case "starting": self = .starting
        case "connected": self = .connected
        case "reconnecting": self = .reconnecting
        case "failed": self = .failed
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .stopped: "stopped"
        case .starting: "starting"
        case .connected: "connected"
        case .reconnecting: "reconnecting"
        case .failed: "failed"
        case .other(let name): name
        }
    }
}

/// Why the link's connection is not up.
public enum CloudConnectorReason: Sendable, Hashable {
    case missing
    case neverConnected
    case originUnconfirmed
    case refused
    case socketUnavailable
    case token
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "missing": self = .missing
        case "never_connected": self = .neverConnected
        case "origin_unconfirmed": self = .originUnconfirmed
        case "refused": self = .refused
        case "socket_unavailable": self = .socketUnavailable
        case "token": self = .token
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .missing: "missing"
        case .neverConnected: "never_connected"
        case .originUnconfirmed: "origin_unconfirmed"
        case .refused: "refused"
        case .socketUnavailable: "socket_unavailable"
        case .token: "token"
        case .other(let name): name
        }
    }
}

/// Where the sign-in address stands after a link.
public enum CloudSignInAddressState: Sendable, Hashable {
    case moved
    case kept
    case pending
    case waiting
    case notPutBack
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "moved": self = .moved
        case "kept": self = .kept
        case "pending": self = .pending
        case "waiting": self = .waiting
        case "not_put_back": self = .notPutBack
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .moved: "moved"
        case .kept: "kept"
        case .pending: "pending"
        case .waiting: "waiting"
        case .notPutBack: "not_put_back"
        case .other(let name): name
        }
    }
}

/// Why a link did not complete.
public enum CloudLinkFailure: Sendable, Hashable {
    case denied
    case expired
    case refused
    case unlinked
    case unreadable
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "denied": self = .denied
        case "expired": self = .expired
        case "refused": self = .refused
        case "unlinked": self = .unlinked
        case "unreadable": self = .unreadable
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .denied: "denied"
        case .expired: "expired"
        case .refused: "refused"
        case .unlinked: "unlinked"
        case .unreadable: "unreadable"
        case .other(let name): name
        }
    }
}

/// Where a bulk action job is.
public enum BulkJobStatus: Sendable, Hashable {
    case queued
    case inProgress
    case completed
    case failed
    case canceled
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "queued": self = .queued
        case "in_progress": self = .inProgress
        case "completed": self = .completed
        case "failed": self = .failed
        case "canceled": self = .canceled
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .queued: "queued"
        case .inProgress: "in_progress"
        case .completed: "completed"
        case .failed: "failed"
        case .canceled: "canceled"
        case .other(let name): name
        }
    }
}

/// The kind of setting a bulk action had to rewrite.
public enum BulkSettingKind: Sendable, Hashable {
    case folder
    case view
    case webhook
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "folder": self = .folder
        case "view": self = .view
        case "webhook": self = .webhook
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .folder: "folder"
        case .view: "view"
        case .webhook: "webhook"
        case .other(let name): name
        }
    }
}

/// Why a bulk action could not rewrite a setting.
public enum BulkSettingReason: Sendable, Hashable {
    case notPermitted
    case filterTerm
    case placementConflict
    case subtypes
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "not_permitted": self = .notPermitted
        case "filter_term": self = .filterTerm
        case "placement_conflict": self = .placementConflict
        case "subtypes": self = .subtypes
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .notPermitted: "not_permitted"
        case .filterTerm: "filter_term"
        case .placementConflict: "placement_conflict"
        case .subtypes: "subtypes"
        case .other(let name): name
        }
    }
}

/// What a restore leaves for the owner to set up again.
public enum NotRestoredKind: Sendable, Hashable {
    case signIn
    case keys
    case apps
    case webhooks
    case inboundEndpoints
    case connectorKeys
    case addresses
    case name
    case logs
    case enforcement
    case telemetry
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "sign_in": self = .signIn
        case "keys": self = .keys
        case "apps": self = .apps
        case "webhooks": self = .webhooks
        case "inbound_endpoints": self = .inboundEndpoints
        case "connector_keys": self = .connectorKeys
        case "addresses": self = .addresses
        case "name": self = .name
        case "logs": self = .logs
        case "enforcement": self = .enforcement
        case "telemetry": self = .telemetry
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .signIn: "sign_in"
        case .keys: "keys"
        case .apps: "apps"
        case .webhooks: "webhooks"
        case .inboundEndpoints: "inbound_endpoints"
        case .connectorKeys: "connector_keys"
        case .addresses: "addresses"
        case .name: "name"
        case .logs: "logs"
        case .enforcement: "enforcement"
        case .telemetry: "telemetry"
        case .other(let name): name
        }
    }
}

/// An enforcement lever.
public enum EnforcementLever: Sendable, Hashable {
    case strictMode
    case sourceAllowlist
    case sourceFilter
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "strict_mode": self = .strictMode
        case "source_allowlist": self = .sourceAllowlist
        case "source_filter": self = .sourceFilter
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .strictMode: "strict_mode"
        case .sourceAllowlist: "source_allowlist"
        case .sourceFilter: "source_filter"
        case .other(let name): name
        }
    }
}

/// What moving the sign-in address does.
public enum AddressConsequenceCode: Sendable, Hashable {
    case browserSessionsEnd
    case passkeysUnusable
    case appsSignInAgain
    case addressRemoved
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "browser_sessions_end": self = .browserSessionsEnd
        case "passkeys_unusable": self = .passkeysUnusable
        case "apps_sign_in_again": self = .appsSignInAgain
        case "address_removed": self = .addressRemoved
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .browserSessionsEnd: "browser_sessions_end"
        case .passkeysUnusable: "passkeys_unusable"
        case .appsSignInAgain: "apps_sign_in_again"
        case .addressRemoved: "address_removed"
        case .other(let name): name
        }
    }
}

/// What to do after the sign-in address moved.
public enum AddressNextStepCode: Sendable, Hashable {
    case signIn
    case addPasskey
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "sign_in": self = .signIn
        case "add_passkey": self = .addPasskey
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .signIn: "sign_in"
        case .addPasskey: "add_passkey"
        case .other(let name): name
        }
    }
}

/// Whether a credential may read or write an edge type.
public enum EdgeTypeAccess: Sendable, Hashable {
    case read
    case write
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "read": self = .read
        case "write": self = .write
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .read: "read"
        case .write: "write"
        case .other(let name): name
        }
    }
}

/// What kind of credential a call used.
public enum CredentialKind: Sendable, Hashable {
    case key
    case app
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "key": self = .key
        case "app": self = .app
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .key: "key"
        case .app: "app"
        case .other(let name): name
        }
    }
}

/// How an export is written.
public enum ExportFormat: Sendable, Hashable {
    case ndjson
    case archive
    /// A value this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "ndjson": self = .ndjson
        case "archive": self = .archive
        default: self = .other(rawValue)
        }
    }

    /// The value as the server names it.
    public var rawValue: String {
        switch self {
        case .ndjson: "ndjson"
        case .archive: "archive"
        case .other(let name): name
        }
    }
}
