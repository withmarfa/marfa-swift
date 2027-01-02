import Foundation
import Marfa

/// One thing the owner should look at.
public struct AttentionItem: Sendable, Hashable, Identifiable {
    public let kind: AttentionKind
    /// What the item is about: a job name, a key ID, a setting name and so on, by `kind`.
    public let reference: String
    public let title: String
    public let description: String
    /// The keys of the settings to change to clear the concern, in the order to set them.
    ///
    /// Empty where there is none to change. Some lists offer alternatives, such as a backup folder or an object store.
    public let settings: [String]

    public var id: String { "\(kind.rawValue):\(reference)" }
}

/// The instance-wide counters `GET /metrics` answers, apart from file and disk usage, which ``Server/storageUsage(timeout:)``
/// reads.
public struct InstanceMetrics: Sendable, Hashable {
    public struct Process: Sendable, Hashable {
        public let version: String
        public let memoryBytes: Int64?
        public let peakMemoryBytes: Int64?
        public let userCPUSeconds: Double?
        public let systemCPUSeconds: Double?
    }

    /// How many rows each table holds; `nil` where the server could not count them.
    public struct Rows: Sendable, Hashable {
        public let items: Int64?
        public let versions: Int64?
        public let eventLog: Int64?
        public let auditLog: Int64?
    }

    public let itemCount: Int
    /// Items by state, keyed as the server names the state.
    public let itemsByState: [String: Int]
    public let coreTypes: Int
    public let registeredTypes: Int
    public let pluginTypes: Int
    public let keyCount: Int
    public let webhookCount: Int
    public let uptime: Duration
    public let process: Process
    public let rows: Rows
}

/// An entry of the audit log.
public struct AuditEntry: Sendable, Hashable, Identifiable {
    /// Who made the change.
    public enum Actor: Sendable, Hashable {
        /// A sign-in: the owner's browser, an app, a key or the local command.
        case signIn(kind: ItemSnapshot.Writer.Kind, id: String, name: String)
        /// Marfa itself.
        case server
    }

    public let id: String
    public let createdAt: Date
    /// `nil` where the server recorded no actor, as for a change it made itself.
    public let actor: Actor?
    public let keyID: String?
    public let action: String
    public let resourceType: String
    public let resourceID: String?
    public let clientIP: String?
    /// What the server recorded about the change; its members differ by `action`, so they come back as written.
    public let details: JSONObject
}

/// What ``Server/auditLog(_:after:limit:timeout:)`` narrows the log to; a field left `nil` narrows nothing.
public struct AuditFilter: Sendable, Hashable {
    /// The groups the log is sorted into.
    public enum Kind: String, Sendable, Hashable, CaseIterable {
        /// Sign-ins, keys, folders and the profile.
        case access
        /// Items, edges, types, files and restores.
        case data
        /// Configuration, webhooks and connectors.
        case settings
        /// What Marfa does on its own.
        case housekeeping
    }

    public var action: String?
    public var resourceType: String?
    public var resourceID: String?
    public var kind: Kind?
    /// Entries that hold every word, in any order, ignoring ASCII case; at most 200 characters.
    public var text: String?
    public var createdAfter: Date?
    public var createdBefore: Date?

    public init(
        action: String? = nil, resourceType: String? = nil, resourceID: String? = nil, kind: Kind? = nil,
        text: String? = nil, createdAfter: Date? = nil, createdBefore: Date? = nil
    ) {
        self.action = action
        self.resourceType = resourceType
        self.resourceID = resourceID
        self.kind = kind
        self.text = text
        self.createdAfter = createdAfter
        self.createdBefore = createdBefore
    }
}

/// One page of the audit log, newest first.
public struct AuditPage: Sendable, Hashable {
    public let entries: [AuditEntry]
    /// Pass this as `after` for the next page; `nil` on the last.
    ///
    /// A page can be short, or empty, with more to follow, so stop only when this is `nil`.
    public let next: String?
}

/// A background job, with what its last run did.
public struct HousekeepingJob: Sendable, Hashable, Identifiable {
    public let name: String
    public let interval: Duration
    public let nextRunAt: Date
    /// When the run that holds the job now started, or `nil` where none does.
    public let runningSince: Date?
    public let lastStartedAt: Date?
    public let lastFinishedAt: Date?
    public let lastOutcome: JobOutcome?
    public let lastError: String?
    /// What the last run counted; its members differ by job, so they come back as written.
    public let lastResult: JSONObject?

    public var id: String { name }
}

/// A housekeeping run the owner asked for.
public struct HousekeepingRun: Sendable, Hashable {
    public let name: String
    public let startedAt: Date
    public let finishedAt: Date
    /// A run that failed still comes back, with the failure in ``error``.
    public let outcome: JobOutcome
    public let result: JSONObject?
    public let error: String?
}

/// The release the server runs, the newest it found, and how it moves to it.
public struct UpdateStatus: Sendable, Hashable {
    public struct Failure: Sendable, Hashable {
        public let at: Date?
        public let message: String
    }

    public struct Release: Sendable, Hashable {
        public let release: String
        public let publishedAt: Date
    }

    public struct Progress: Sendable, Hashable {
        public let state: UpdateState
        /// The release being moved to, while one is.
        public let release: String?
    }

    public struct Finished: Sendable, Hashable {
        public let outcome: UpdateOutcome
        public let release: String
        public let finishedAt: Date
        public let reason: String?
    }

    public let release: String
    public let checkEnabled: Bool
    public let checkedAt: Date?
    public let checkError: Failure?
    /// The newest release found, or `nil` where none was.
    public let latest: Release?
    /// Whether ``latest`` is newer than the release running; when `false`, ``Server/startUpdate(expecting:timeout:)``
    /// is refused with ``OwnerRefusal/updateNotReady``.
    public let isAvailable: Bool
    public let method: UpdateMethod
    /// What the owner does on the server's host, where ``method`` is ``UpdateMethod/manual``.
    public let step: String?
    public let progress: Progress
    public let last: Finished?
}

extension Server {
    /// What needs the owner's attention; empty when every check finished without a concern.
    ///
    /// A check that fails or runs out of time is an item of kind ``AttentionKind/unavailable``. Needs `instance.read`.
    public func attention(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> [AttentionItem] {
        let data = try await send("GET", "/attention", timeout: timeout)
        return try connectorParse("what needs attention", data) { object in
            try object.entries("data").map {
                AttentionItem(
                    kind: .init(rawValue: try $0.text("kind")), reference: try $0.text("reference"),
                    title: try $0.text("title"), description: try $0.text("description"),
                    settings: try $0.optionalTexts("settings") ?? [])
            }
        }
    }

    /// The instance-wide counters.
    ///
    /// Needs `instance.read`; the counts include items outside the sign-in's own reach.
    public func metrics(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> InstanceMetrics {
        let data = try await send("GET", "/metrics", timeout: timeout)
        return try connectorParse("the metrics", data) { object in
            let items = try object.object("items")
            let types = try object.object("types")
            let process = try object.object("process")
            let rows = try object.object("storage").object("rows")
            let uptime = try object.number("uptime_seconds")
            guard let count = Int(exactly: try items.bytes("total")) else { throw ConnectorReadFault() }
            return InstanceMetrics(
                itemCount: count, itemsByState: try items.counts("by_state"), coreTypes: try types.count("core"),
                registeredTypes: try types.count("registered"), pluginTypes: try types.count("plugin"),
                keyCount: try object.object("keys").count("total"),
                webhookCount: try object.object("webhooks").count("total"), uptime: .seconds(uptime),
                process: .init(
                    version: try process.text("version"), memoryBytes: try process.optionalBytes("memory_rss_bytes"),
                    peakMemoryBytes: try process.optionalBytes("memory_rss_peak_bytes"),
                    userCPUSeconds: try process.optionalNumber("cpu_user_seconds"),
                    systemCPUSeconds: try process.optionalNumber("cpu_system_seconds")),
                rows: .init(
                    items: try rows.optionalBytes("items"), versions: try rows.optionalBytes("versions"),
                    eventLog: try rows.optionalBytes("event_log"), auditLog: try rows.optionalBytes("audit_log")))
        }
    }

    /// One page of the audit log, newest first, narrowed by `filter`.
    ///
    /// `limit` is 1 to 200, and the server's default applies when it is `nil`. Throws ``MarfaError/invalid(message:)``
    /// before a request is sent for a `limit` outside that, or for `filter.text` over 200 characters. Needs
    /// `audit.read`.
    public func auditLog(
        _ filter: AuditFilter = AuditFilter(), after cursor: String? = nil, limit: Int? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> AuditPage {
        var query: [URLQueryItem] = []
        func add(_ name: String, _ value: String?) { if let value { query.append(.init(name: name, value: value)) } }
        add("action", filter.action)
        add("resource_type", filter.resourceType)
        add("resource_id", filter.resourceID)
        add("kind", filter.kind?.rawValue)
        if let text = filter.text {
            guard text.count <= 200 else { throw .invalid(message: "the words to look for are at most 200 characters") }
            add("q", text)
        }
        add("created_after", filter.createdAfter.map { ServerDates.text($0) })
        add("created_before", filter.createdBefore.map { ServerDates.text($0) })
        if let limit = try Server.queryNumber("limit", limit, in: 1...200, what: "a page of the audit log") {
            query.append(limit)
        }
        add("cursor", cursor)
        let data = try await send("GET", "/audit", query: query, timeout: timeout)
        return try connectorParse("the audit log", data) { object in
            AuditPage(
                entries: try object.entries("data").map(AuditEntry.init), next: try object.optionalText("next_cursor"))
        }
    }

    /// Every housekeeping job, with its schedule and last run, in one answer.
    ///
    /// Needs `instance.read`.
    public func housekeepingJobs(timeout: Duration = Server.defaultTimeout) async throws(MarfaError)
        -> [HousekeepingJob]
    {
        let data = try await send("GET", "/housekeeping", timeout: timeout)
        let jobs = try connectorParse("the housekeeping jobs", data) { object in
            (try object.entries("data").map(HousekeepingJob.init), object)
        }
        try wholeAnswer("the housekeeping jobs", jobs.1)
        return jobs.0
    }

    /// Runs the housekeeping job `name` now, waits for it to finish and answers what it did.
    ///
    /// A run that failed still answers, with ``HousekeepingRun/outcome`` `.failed`. Raise `timeout` for a job that takes
    /// long. Needs `instance.maintain`. Throws ``OwnerRefusal/housekeepingJobNotFound`` and
    /// ``OwnerRefusal/housekeepingJobRunning``.
    public func runHousekeeping(
        _ name: String, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> HousekeepingRun {
        guard name.wholeMatch(of: /[a-z][a-z0-9-]*/) != nil else {
            throw .invalid(message: "a housekeeping job's name is lowercase letters, digits and hyphens, from a letter")
        }
        let data = try await ownerWrite(
            "POST", "/housekeeping/\(Server.segment(name))/run", instanceID: instanceID, timeout: timeout)
        return try connectorParse("a housekeeping run", data) { object in
            HousekeepingRun(
                name: try object.text("name"), startedAt: try object.date("started_at"),
                finishedAt: try object.date("finished_at"), outcome: .init(rawValue: try object.text("outcome")),
                result: try object.optionalObject("result"), error: try object.optionalText("error"))
        }
    }

    /// Takes the server's clock as right, which lets the jobs that delete old records run, and answers the time the server now trusts.
    ///
    /// Needs `instance.maintain`.
    @discardableResult
    public func confirmClock(expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout)
        async throws(MarfaError) -> Date
    {
        let data = try await ownerWrite("POST", "/clock/confirm", instanceID: instanceID, timeout: timeout)
        return try connectorParse("the clock check", data) { try $0.date("confirmed_at") }
    }

    /// The release the server runs and whether a newer one waits.
    ///
    /// Needs `instance.read`.
    public func updateStatus(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> UpdateStatus {
        let data = try await send("GET", "/update", timeout: timeout)
        return try connectorParse("the update status", data, UpdateStatus.init)
    }

    /// Starts the update to the newest release, and answers the status as the update begins.
    ///
    /// The server checks who made the download, swaps its programs and restarts, so calls fail for a while after; read
    /// ``updateStatus(timeout:)`` until ``UpdateStatus/progress`` is `.idle` and ``UpdateStatus/last`` names the
    /// outcome. Needs `instance.maintain`. Throws ``OwnerRefusal/updateNotReady`` where none is available and
    /// ``OwnerRefusal/updateUnavailable(release:step:)`` for a server that cannot update itself.
    public func startUpdate(expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout)
        async throws(MarfaError) -> UpdateStatus
    {
        let data = try await ownerWrite("POST", "/update", instanceID: instanceID, timeout: timeout)
        return try connectorParse("the start of an update", data, UpdateStatus.init)
    }
}

extension AuditEntry {
    fileprivate init(_ object: JSONObject) throws {
        let actor: Actor?
        if let value = try object.optionalObject("actor") {
            let kind = try value.text("kind")
            actor =
                kind == "server"
                ? .server : .signIn(kind: .init(rawValue: kind), id: try value.text("id"), name: try value.text("name"))
        } else {
            actor = nil
        }
        self.init(
            id: try object.text("id"), createdAt: try object.date("created_at"), actor: actor,
            keyID: try object.optionalText("key_id"), action: try object.text("action"),
            resourceType: try object.text("resource_type"), resourceID: try object.optionalText("resource_id"),
            clientIP: try object.optionalText("client_ip"), details: try object.object("details"))
    }
}

extension HousekeepingJob {
    fileprivate init(_ object: JSONObject) throws {
        self.init(
            name: try object.text("name"), interval: .seconds(try object.bytes("interval_seconds")),
            nextRunAt: try object.date("next_run_at"), runningSince: try object.optionalDate("running_since"),
            lastStartedAt: try object.optionalDate("last_started_at"),
            lastFinishedAt: try object.optionalDate("last_finished_at"),
            lastOutcome: try object.optionalText("last_outcome").map(JobOutcome.init(rawValue:)),
            lastError: try object.optionalText("last_error"), lastResult: try object.optionalObject("last_result"))
    }
}

extension UpdateStatus {
    fileprivate init(_ object: JSONObject) throws {
        let progress = try object.object("progress")
        self.init(
            release: try object.text("release"), checkEnabled: try object.flag("check_enabled"),
            checkedAt: try object.optionalDate("checked_at"),
            checkError: try object.optionalObject("check_error").map {
                Failure(at: try $0.optionalDate("at"), message: try $0.text("message"))
            },
            latest: try object.optionalObject("latest").map {
                Release(release: try $0.text("release"), publishedAt: try $0.date("published_at"))
            },
            isAvailable: try object.flag("available"), method: .init(rawValue: try object.text("method")),
            step: try object.optionalText("step"),
            progress: Progress(
                state: .init(rawValue: try progress.text("state")), release: try progress.optionalText("release")),
            last: try object.optionalObject("last").map {
                Finished(
                    outcome: .init(rawValue: try $0.text("outcome")), release: try $0.text("release"),
                    finishedAt: try $0.date("finished_at"), reason: try $0.optionalText("reason"))
            })
    }
}
