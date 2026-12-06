import Foundation

/// What kind of concern an attention item reports.
public enum AttentionKind: Sendable, Hashable, WireName {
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

    static let known: [(name: String, value: AttentionKind)] = [
        ("health", .health),
        ("job", .job),
        ("connector", .connector),
        ("folder", .folder),
        ("key", .key),
        ("webhook", .webhook),
        ("backup", .backup),
        ("setting", .setting),
        ("clock", .clock),
        ("fault", .fault),
        ("unavailable", .unavailable),
    ]
    static func unknown(_ name: String) -> AttentionKind { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// How a housekeeping run ended.
public enum JobOutcome: Sendable, Hashable, WireName {
    case succeeded
    case failed
    case held
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: JobOutcome)] = [
        ("succeeded", .succeeded),
        ("failed", .failed),
        ("held", .held),
    ]
    static func unknown(_ name: String) -> JobOutcome { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// How the server moves to a newer release.
public enum UpdateMethod: Sendable, Hashable, WireName {
    case server
    case manual
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: UpdateMethod)] = [("server", .server), ("manual", .manual)]
    static func unknown(_ name: String) -> UpdateMethod { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// Where a running update is.
public enum UpdateState: Sendable, Hashable, WireName {
    case idle
    case fetching
    case checking
    case swapping
    case restarting
    case settling
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: UpdateState)] = [
        ("idle", .idle),
        ("fetching", .fetching),
        ("checking", .checking),
        ("swapping", .swapping),
        ("restarting", .restarting),
        ("settling", .settling),
    ]
    static func unknown(_ name: String) -> UpdateState { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// How the last update ended.
public enum UpdateOutcome: Sendable, Hashable, WireName {
    case succeeded
    case failed
    case rolledBack
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: UpdateOutcome)] = [
        ("succeeded", .succeeded),
        ("failed", .failed),
        ("rolled_back", .rolledBack),
    ]
    static func unknown(_ name: String) -> UpdateOutcome { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// What a blob store is.
public enum BlobStoreKind: Sendable, Hashable, WireName {
    case disk
    case folder
    case s3
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: BlobStoreKind)] = [("disk", .disk), ("folder", .folder), ("s3", .s3)]
    static func unknown(_ name: String) -> BlobStoreKind { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// Where the link to Marfa Cloud stands.
public enum CloudLinkState: Sendable, Hashable, WireName {
    case notLinked
    case linking
    case linked
    case failed
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: CloudLinkState)] = [
        ("not_linked", .notLinked),
        ("linking", .linking),
        ("linked", .linked),
        ("failed", .failed),
    ]
    static func unknown(_ name: String) -> CloudLinkState { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// Whether the link's connection to Marfa Cloud is up.
public enum CloudConnectorState: Sendable, Hashable, WireName {
    case stopped
    case starting
    case connected
    case reconnecting
    case failed
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: CloudConnectorState)] = [
        ("stopped", .stopped),
        ("starting", .starting),
        ("connected", .connected),
        ("reconnecting", .reconnecting),
        ("failed", .failed),
    ]
    static func unknown(_ name: String) -> CloudConnectorState { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// Why the link's connection is not up.
public enum CloudConnectorReason: Sendable, Hashable, WireName {
    case missing
    case neverConnected
    case originUnconfirmed
    case refused
    case socketUnavailable
    case token
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: CloudConnectorReason)] = [
        ("missing", .missing),
        ("never_connected", .neverConnected),
        ("origin_unconfirmed", .originUnconfirmed),
        ("refused", .refused),
        ("socket_unavailable", .socketUnavailable),
        ("token", .token),
    ]
    static func unknown(_ name: String) -> CloudConnectorReason { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// Where the sign-in address stands after a link.
public enum CloudSignInAddressState: Sendable, Hashable, WireName {
    case moved
    case kept
    case pending
    case waiting
    case notPutBack
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: CloudSignInAddressState)] = [
        ("moved", .moved),
        ("kept", .kept),
        ("pending", .pending),
        ("waiting", .waiting),
        ("not_put_back", .notPutBack),
    ]
    static func unknown(_ name: String) -> CloudSignInAddressState { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// Why a link did not complete.
public enum CloudLinkFailure: Sendable, Hashable, WireName {
    case denied
    case expired
    case refused
    case unlinked
    case unreadable
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: CloudLinkFailure)] = [
        ("denied", .denied),
        ("expired", .expired),
        ("refused", .refused),
        ("unlinked", .unlinked),
        ("unreadable", .unreadable),
    ]
    static func unknown(_ name: String) -> CloudLinkFailure { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// Where a bulk action job is.
public enum BulkJobStatus: Sendable, Hashable, WireName {
    case queued
    case inProgress
    case completed
    case failed
    case canceled
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: BulkJobStatus)] = [
        ("queued", .queued),
        ("in_progress", .inProgress),
        ("completed", .completed),
        ("failed", .failed),
        ("canceled", .canceled),
    ]
    static func unknown(_ name: String) -> BulkJobStatus { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// The kind of setting a bulk action had to rewrite.
public enum BulkSettingKind: Sendable, Hashable, WireName {
    case folder
    case view
    case webhook
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: BulkSettingKind)] = [
        ("folder", .folder),
        ("view", .view),
        ("webhook", .webhook),
    ]
    static func unknown(_ name: String) -> BulkSettingKind { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// Why a bulk action could not rewrite a setting.
public enum BulkSettingReason: Sendable, Hashable, WireName {
    case notPermitted
    case filterTerm
    case placementConflict
    case subtypes
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: BulkSettingReason)] = [
        ("not_permitted", .notPermitted),
        ("filter_term", .filterTerm),
        ("placement_conflict", .placementConflict),
        ("subtypes", .subtypes),
    ]
    static func unknown(_ name: String) -> BulkSettingReason { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// What a restore leaves for the owner to set up again.
public enum NotRestoredKind: Sendable, Hashable, WireName {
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

    static let known: [(name: String, value: NotRestoredKind)] = [
        ("sign_in", .signIn),
        ("keys", .keys),
        ("apps", .apps),
        ("webhooks", .webhooks),
        ("inbound_endpoints", .inboundEndpoints),
        ("connector_keys", .connectorKeys),
        ("addresses", .addresses),
        ("name", .name),
        ("logs", .logs),
        ("enforcement", .enforcement),
        ("telemetry", .telemetry),
    ]
    static func unknown(_ name: String) -> NotRestoredKind { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// An enforcement lever.
public enum EnforcementLever: Sendable, Hashable, WireName {
    case strictMode
    case sourceAllowlist
    case sourceFilter
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: EnforcementLever)] = [
        ("strict_mode", .strictMode),
        ("source_allowlist", .sourceAllowlist),
        ("source_filter", .sourceFilter),
    ]
    static func unknown(_ name: String) -> EnforcementLever { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// What moving the sign-in address does.
public enum AddressConsequenceCode: Sendable, Hashable, WireName {
    case browserSessionsEnd
    case passkeysUnusable
    case appsSignInAgain
    case addressRemoved
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: AddressConsequenceCode)] = [
        ("browser_sessions_end", .browserSessionsEnd),
        ("passkeys_unusable", .passkeysUnusable),
        ("apps_sign_in_again", .appsSignInAgain),
        ("address_removed", .addressRemoved),
    ]
    static func unknown(_ name: String) -> AddressConsequenceCode { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// What to do after the sign-in address moved.
public enum AddressNextStepCode: Sendable, Hashable, WireName {
    case signIn
    case addPasskey
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: AddressNextStepCode)] = [
        ("sign_in", .signIn),
        ("add_passkey", .addPasskey),
    ]
    static func unknown(_ name: String) -> AddressNextStepCode { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// Whether a credential may read or write an edge type.
public enum EdgeTypeAccess: Sendable, Hashable, WireName {
    case read
    case write
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: EdgeTypeAccess)] = [("read", .read), ("write", .write)]
    static func unknown(_ name: String) -> EdgeTypeAccess { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// What kind of credential a call used.
public enum CredentialKind: Sendable, Hashable, WireName {
    case key
    case app
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: CredentialKind)] = [("key", .key), ("app", .app)]
    static func unknown(_ name: String) -> CredentialKind { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}

/// How an export is written.
public enum ExportFormat: Sendable, Hashable, WireName {
    case ndjson
    case archive
    /// A value this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: ExportFormat)] = [("ndjson", .ndjson), ("archive", .archive)]
    static func unknown(_ name: String) -> ExportFormat { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    /// The value as the server names it.
    public var rawValue: String { wire }
}
