import Foundation
import Marfa

/// Which items a bulk action reaches.
///
/// With nothing set it reaches every item the credential can write.
public struct BulkFilter: Sendable, Hashable {
    public var type: String?
    public var state: ItemState?
    public var source: String?
    public var tier: Tier?
    public var tags: [String]
    public var occurredAfter: Date?
    public var occurredBefore: Date?
    /// A filter expression, as `GET /items` takes in `filter`.
    public var expression: String?
    /// The zone whose today a relative date in `expression` counts from, or the device's when `nil`.
    ///
    /// Where the device's zone has no IANA name, a relative date with `nil` here is refused `invalid`.
    public var timeZone: TimeZone?

    public init(
        type: String? = nil, state: ItemState? = nil, source: String? = nil, tier: Tier? = nil, tags: [String] = [],
        occurredAfter: Date? = nil, occurredBefore: Date? = nil, expression: String? = nil,
        timeZone: TimeZone? = nil
    ) {
        self.type = type
        self.state = state
        self.source = source
        self.tier = tier
        self.tags = tags
        self.occurredAfter = occurredAfter
        self.occurredBefore = occurredBefore
        self.expression = expression
        self.timeZone = timeZone
    }
}

/// What a bulk action does to each item it matches.
public enum BulkAction: Sendable, Hashable {
    /// The states an item moves to by a bulk action; `revoked` is not one.
    public enum Destination: String, Sendable, Hashable {
        case active
        case archived
        case trashed
    }

    case transition(to: Destination)
    /// Deletes the items for good. A purge that is not `confirmed` is refused with ``OwnerRefusal/purgeNotConfirmed``
    /// unless it is a dry run; `expectedIDs` limits it to the items both listed and matched.
    case purge(confirmed: Bool, expectedIDs: [String]? = nil)
    case updateTags(add: [String], remove: [String])
    case updateTier(Tier)
    case updateProperties(JSONObject)
    /// Sets each item's own time, which overrides the one its type derives.
    case updateOccurredAt(Date)
}

/// An item a bulk action could not change.
public struct BulkItemError: Sendable, Hashable {
    public let id: String
    public let code: String
    public let message: String
}

/// A folder, view or webhook whose filter held the matched items, and what happened to it.
public struct BulkSettingNote: Sendable, Hashable {
    public let kind: BulkSettingKind
    public let id: String?
    public let field: String
    public let reason: BulkSettingReason?
    public let message: String?
    /// The refusal code that stopped it, where one did.
    public let errorCode: String?
}

/// What a bulk action matched and did, or with a dry run would match.
public struct BulkActionResult: Sendable, Hashable {
    public let action: String
    public let matched: Int
    public let succeeded: Int
    public let errored: Int
    public let isDryRun: Bool
    /// The IDs a dry run matched.
    public let ids: [String]
    public let errors: [BulkItemError]
    public let blobHashesReferenced: Int?
    public let settings: [BulkSettingNote]
    public let settingsLeft: [BulkSettingNote]
    public let remaining: Int?
    public let remainingIsHidden: Bool
    public let settingsRewritten: Bool?
    /// The code of the refusal that stopped the settings from being rewritten.
    public let settingsErrorCode: String?
}

/// A bulk action that runs on the server, from queued to finished.
public struct BulkJob: Sendable, Hashable {
    public let id: String
    public let action: String
    public let status: BulkJobStatus
    public let matched: Int
    public let processed: Int
    public let succeeded: Int
    public let errored: Int
    public let startedAt: Date?
    public let finishedAt: Date?
    public let error: String?
    /// What it did, once it has finished.
    public let result: BulkActionResult?

    /// Whether the job ended, by completing, failing or being canceled; a status this build does not know is not.
    public var isFinished: Bool {
        switch status {
        case .completed, .failed, .canceled: true
        case .queued, .inProgress, .other: false
        }
    }

    fileprivate var isRunning: Bool {
        switch status {
        case .queued, .inProgress: true
        case .completed, .failed, .canceled, .other: false
        }
    }
}

/// One page of emptying the trash.
public struct TrashEmptying: Sendable, Hashable {
    public struct Failure: Sendable, Hashable {
        public let id: String
        public let code: String
        public let message: String
        /// Whether the server could not confirm if the item was deleted; read it before deleting it again.
        public let outcomeIsUnknown: Bool
    }

    public let purged: Int
    public let failures: [Failure]
    /// Where the next page starts, or `nil` once the whole trash has been tried.
    ///
    /// The trash still holds every item named in ``failures``; `nil` does not mean it is empty.
    public let next: String?
}

extension Server {
    /// What `action` would match and do, with nothing changed.
    ///
    /// Needs permission to write the matched items.
    ///
    /// Throws ``OwnerRefusal/bulkCapExceeded(cap:)`` where more than `maxItems` (10,000 where none is given) match.
    public func previewBulkAction(
        _ action: BulkAction, matching filter: BulkFilter = BulkFilter(), maxItems: Int? = nil,
        expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> BulkActionResult {
        let body = try Server.bulkBody(action, filter, maxItems: maxItems, enableFanout: false, dryRun: true)
        let data = try await ownerWrite(
            "POST", "/items/bulk-actions", body: .object(body), instanceID: instanceID, timeout: timeout)
        return try connectorParse("a bulk action preview", data) { object in
            guard object["id"] == nil else { throw ConnectorReadFault() }
            return try BulkActionResult(object)
        }
    }

    /// Queues `action` for every item `filter` matches now, and answers the job as it begins.
    ///
    /// Read the job with ``bulkJob(_:timeout:)``, or wait for it with
    /// ``finishedBulkJob(_:pollingEvery:timeout:)``. Items the job already processed stay processed when it is
    /// canceled.
    ///
    /// With `enableFanout` the changes also reach outbound webhooks. An `idempotencyKey` makes a repeat
    /// of the same request answer the first job.
    ///
    /// Throws ``OwnerRefusal/idempotencyKeyReused`` for a key first used for another request,
    /// ``OwnerRefusal/purgeNotConfirmed`` and ``OwnerRefusal/bulkCapExceeded(cap:)``.
    public func startBulkAction(
        _ action: BulkAction, matching filter: BulkFilter = BulkFilter(), maxItems: Int? = nil,
        enableFanout: Bool = false, idempotencyKey: String? = nil, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> BulkJob {
        let body = try Server.bulkBody(action, filter, maxItems: maxItems, enableFanout: enableFanout, dryRun: false)
        var headers: [String: String] = [:]
        if let idempotencyKey {
            guard !idempotencyKey.isEmpty, idempotencyKey.count <= 255 else {
                throw .invalid(message: "an idempotency key is 1 to 255 characters")
            }
            headers["Idempotency-Key"] = idempotencyKey
        }
        let data = try await ownerWrite(
            "POST", "/items/bulk-actions", body: .object(body), instanceID: instanceID, headers: headers,
            timeout: timeout)
        return try connectorParse("a bulk action", data) { object in
            guard object["id"] != nil else { throw ConnectorReadFault() }
            return try BulkJob(object)
        }
    }

    /// A bulk action job's status and counts, and its result once it has finished.
    ///
    /// Throws ``OwnerRefusal/bulkJobNotFound``.
    public func bulkJob(_ id: String, timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> BulkJob {
        let data = try await send("GET", "/items/bulk-actions/jobs/\(Server.segment(id))", timeout: timeout)
        return try connectorParse("a bulk action job", data, BulkJob.init)
    }

    /// Cancels a job and answers it as it now stands.
    ///
    /// A job that already finished is left as it is.
    ///
    /// Throws ``OwnerRefusal/bulkJobNotFound``.
    public func cancelBulkJob(
        _ id: String, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> BulkJob {
        let data = try await ownerWrite(
            "POST", "/items/bulk-actions/jobs/\(Server.segment(id))/cancel", instanceID: instanceID, timeout: timeout)
        return try connectorParse("the cancellation of a bulk action job", data, BulkJob.init)
    }

    /// Reads the job every `interval` until it has completed, failed or been canceled by anyone, and answers it.
    ///
    /// A job whose status this build does not know is answered as it stands, with ``BulkJobStatus/other(_:)``.
    ///
    /// Canceling the task stops the waiting and throws ``MarfaError/canceled(message:)``; the job goes on.
    public func finishedBulkJob(
        _ job: BulkJob, pollingEvery interval: Duration = .seconds(1), timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> BulkJob {
        var current = job
        while current.isRunning {
            do {
                try await Task.sleep(for: interval)
            } catch {
                throw .canceled(message: "waiting for the bulk action job was canceled")
            }
            current = try await bulkJob(job.id, timeout: timeout)
        }
        return current
    }

    /// Deletes up to 200 items from the trash for good, starting `after` the cursor of the page before.
    ///
    /// Needs `items.purge`.
    ///
    /// An item whose state or version changed meanwhile stays and is named in ``TrashEmptying/failures``.
    public func emptyTrash(
        after cursor: String? = nil, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> TrashEmptying {
        let data = try await ownerWrite(
            "POST", "/trash/empty", query: cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [],
            instanceID: instanceID, timeout: timeout)
        return try connectorParse("the emptying of the trash", data) { object in
            TrashEmptying(
                purged: try object.optionalCount("purged") ?? 0,
                failures: try object.entries("failures").map {
                    TrashEmptying.Failure(
                        id: try $0.text("id"), code: try $0.text("code"), message: try $0.text("message"),
                        outcomeIsUnknown: try $0.optionalObject("details")?.optionalText("write_outcome") == "unknown")
                }, next: try object.optionalText("next_cursor"))
        }
    }

    private static func bulkBody(
        _ action: BulkAction, _ filter: BulkFilter, maxItems: Int?, enableFanout: Bool, dryRun: Bool
    ) throws(MarfaError) -> JSONObject {
        var body = JSONObject()
        var matching = JSONObject()
        if let type = filter.type { matching["type"] = .string(type) }
        if let state = filter.state {
            matching["state"] = .string(state.wireName)
        }
        if let source = filter.source { matching["source"] = .string(source) }
        if let tier = filter.tier { matching["tier"] = .string(tier == .library ? "library" : "feed") }
        if !filter.tags.isEmpty { matching["tags"] = .array(filter.tags.map(JSONValue.string)) }
        if let after = filter.occurredAfter { matching["occurred_after"] = .string(ServerDates.text(after)) }
        if let before = filter.occurredBefore { matching["occurred_before"] = .string(ServerDates.text(before)) }
        if let expression = filter.expression { matching["filter"] = .string(expression) }
        if let zone = try timeZone(filter.timeZone, for: filter.expression) { matching["time_zone"] = .string(zone) }
        body["filter"] = .object(matching)
        if dryRun { body["dry_run"] = .bool(true) }
        if let maxItems {
            guard maxItems >= 1 else { throw .invalid(message: "a bulk action matches at least one item") }
            body["max_items"] = .integer(Int64(maxItems))
        }
        if enableFanout { body["enable_fanout"] = .bool(true) }
        switch action {
        case .transition(let destination):
            body["action"] = .string("transition")
            body["state"] = .string(destination.rawValue)
        case .purge(let confirmed, let expectedIDs):
            body["action"] = .string("purge")
            if confirmed { body["confirm"] = .string("PURGE") }
            if let expectedIDs { body["expected_ids"] = .array(expectedIDs.map(JSONValue.string)) }
        case .updateTags(let add, let remove):
            guard !add.isEmpty || !remove.isEmpty else { throw .invalid(message: "a tag change adds or removes a tag") }
            body["action"] = .string("update_tags")
            if !add.isEmpty { body["add"] = .array(add.map(JSONValue.string)) }
            if !remove.isEmpty { body["remove"] = .array(remove.map(JSONValue.string)) }
        case .updateTier(let tier):
            body["action"] = .string("update_tier")
            body["tier"] = .string(tier == .library ? "library" : "feed")
        case .updateProperties(let patch):
            body["action"] = .string("update_properties")
            body["patch"] = .object(patch)
        case .updateOccurredAt(let time):
            body["action"] = .string("update_occurred_at")
            body["occurred_at"] = .string(ServerDates.text(time))
        }
        return body
    }
}

extension BulkActionResult {
    fileprivate init(_ object: JSONObject) throws {
        func notes(_ key: String) throws -> [BulkSettingNote] {
            try (object.optionalEntries(key) ?? []).map {
                BulkSettingNote(
                    kind: .init(rawValue: try $0.text("kind")), id: try $0.optionalText("id"),
                    field: try $0.text("field"),
                    reason: try $0.optionalText("reason").map(BulkSettingReason.init(rawValue:)),
                    message: try $0.optionalText("message"),
                    errorCode: try $0.optionalObject("error")?.text("code"))
            }
        }
        self.init(
            action: try object.text("action"), matched: try object.optionalCount("matched") ?? 0,
            succeeded: try object.optionalCount("succeeded") ?? 0, errored: try object.optionalCount("errored") ?? 0,
            isDryRun: try object.optionalFlag("dry_run") ?? false, ids: try object.optionalTexts("ids") ?? [],
            errors: try (object.optionalEntries("errors") ?? []).map {
                BulkItemError(id: try $0.text("id"), code: try $0.text("code"), message: try $0.text("message"))
            }, blobHashesReferenced: try object.optionalCount("blob_hashes_referenced"),
            settings: try notes("settings"),
            settingsLeft: try notes("settings_left"), remaining: try object.optionalCount("remaining"),
            remainingIsHidden: try object.optionalFlag("remaining_hidden") ?? false,
            settingsRewritten: try object.optionalFlag("settings_rewritten"),
            settingsErrorCode: try object.optionalObject("settings_error")?.text("code"))
    }
}

extension BulkJob {
    fileprivate init(_ object: JSONObject) throws {
        self.init(
            id: try object.text("id"), action: try object.text("action"),
            status: .init(rawValue: try object.text("status")), matched: try object.optionalCount("matched") ?? 0,
            processed: try object.optionalCount("processed") ?? 0,
            succeeded: try object.optionalCount("succeeded") ?? 0,
            errored: try object.optionalCount("errored") ?? 0, startedAt: try object.optionalDate("started_at"),
            finishedAt: try object.optionalDate("finished_at"), error: try object.optionalText("error"),
            result: try object.optionalObject("result").map(BulkActionResult.init))
    }
}
