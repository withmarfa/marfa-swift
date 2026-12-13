import Foundation
import Marfa

/// Whether a backup was put in the backup folder or object store.
///
/// A newer server may name another outcome.
public enum BackupOutcome: Sendable, Hashable {
    case put
    case other(String)

    public init(rawValue: String) {
        self = rawValue == "put" ? .put : .other(rawValue)
    }

    public var rawValue: String {
        switch self {
        case .put: "put"
        case .other(let value): value
        }
    }
}

/// A backup held in the instance's backup folder or object store.
public struct BackupSummary: Sendable, Hashable {
    public let name: String
    /// The instance that took it, which is not always this one: a new instance restores the one it replaces.
    public let instanceID: String
    public let createdAt: Date
    public let size: Int64
}

/// What taking a backup did.
public struct BackupRun: Sendable, Hashable {
    public let outcome: BackupOutcome
    public let backup: BackupSummary
    public let sentBytes: Int64
    /// Older backups of this instance that thinning removed, and ones it could not remove.
    public let removed: Int
    public let unremoved: Int
    /// Hashes of files the backup could not carry because no store held them.
    public let blobsLost: [String]
    public let blobsWaiting: Int
}

/// What adopting the backup folder forgot.
public struct BackupFolderAdoption: Sendable, Hashable {
    public let storeID: String
    public let replacedStoreID: String
    public let backupsForgotten: Int
    public let copiesForgotten: Int
}

/// What a restore of an archive or backup wrote and skipped.
///
/// The report is read leniently: a count the server leaves out reads as zero, because the restore has finished by the
/// time the report is read.
public struct RestoreReport: Sendable, Hashable {
    public struct NotRestored: Sendable, Hashable {
        public let kind: NotRestoredKind
        public let message: String
    }

    /// The instance this one replaced, where its backups and files stay.
    public struct PreviousInstance: Sendable, Hashable {
        public let instanceID: String
        /// `folder` or `bucket`, or empty where it kept none.
        public let destination: String
        public let keptByPreviousInstance: [String]
        public let message: String
    }

    public struct ConnectorSecret: Sendable, Hashable {
        public let plugin: String
        public let name: String
    }

    public let imported: Int
    public let duplicates: Int
    public let edgesImported: Int
    public let edgesSkipped: Int
    public let edgesSkippedReasons: [String: Int]
    public let blobsImported: Int
    public let entriesSkipped: [String]
    public let lineKindsSkipped: [String]
    /// Hashes of files the archive names and did not carry.
    public let blobsMissing: [String]
    public let typesRegistered: Int
    public let typesSkipped: Int
    public let edgeTypesRegistered: Int
    public let edgeTypesSkipped: Int
    public let typeIconsAdded: Int
    public let typeIconsSkipped: Int
    public let typeIconsSkippedReasons: [String: Int]
    public let sourcesAdded: Int
    public let sourcesSkipped: Int
    public let sourcesSkippedReasons: [String: Int]
    public let pluginsAdded: Int
    public let pluginsSkipped: Int
    public let settingsAdded: Int
    public let settingsSkipped: Int
    public let settingsDropped: [String]
    public let settingsWithoutReceiver: [String]
    public let enforcementAdded: [EnforcementLever]
    public let enforcementSkipped: [EnforcementLever]
    public let typesWithoutWriter: [String]
    public let connectorStatesAdded: Int
    public let connectorStatesSkipped: Int
    public let connectorAgreementsAdded: Int
    public let connectorAgreementsSkipped: Int
    public let connectorMappingsAdded: Int
    public let connectorMappingsSkipped: Int
    public let appVendorsAdded: Int
    public let appVendorsSkipped: Int
    public let rowsImported: Int
    public let rowsSkipped: Int
    /// What the owner sets up again, because an archive never carries it.
    public let notRestored: [NotRestored]
    public let previousInstance: PreviousInstance?
    /// Names of the secrets to set again, such as a connector's key.
    public let secretsToSet: [String]
    public let connectorSecretsToSet: [ConnectorSecret]
    public let backup: BackupSummaryName?

    /// The backup a restore read, by instance and name.
    public struct BackupSummaryName: Sendable, Hashable {
        public let name: String
        public let instanceID: String
    }
}

/// What an archive export holds.
public struct ArchiveFilter: Sendable, Hashable {
    public enum State: Sendable, Hashable {
        case only(ItemState)
        case any
    }

    public var type: String?
    /// With none, everything except the trash.
    public var state: State?
    public var source: String?
    public var occurredAfter: Date?
    public var occurredBefore: Date?

    public init(
        type: String? = nil, state: State? = nil, source: String? = nil, occurredAfter: Date? = nil,
        occurredBefore: Date? = nil
    ) {
        self.type = type
        self.state = state
        self.source = source
        self.occurredAfter = occurredAfter
        self.occurredBefore = occurredBefore
    }
}

/// How an export is written.
public enum ArchiveFormat: Sendable, Hashable {
    /// A tar file that holds the items, their edges and, unless left out, the files, which a restore reads.
    case archive
    /// One JSON line for each item or edge, with no files.
    case ndjson
}

extension Server {
    /// The backups in the backup folder or object store, newest first.
    ///
    /// Needs `backups.manage`.
    public func backups(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> [BackupSummary] {
        let data = try await send("GET", "/backups", timeout: timeout)
        let listing = try connectorParse("the backups", data) { object in
            (try object.entries("data").map(BackupSummary.init), object)
        }
        try wholeAnswer("the backups", listing.1)
        return listing.0
    }

    /// Takes a backup now, whether or not anything changed.
    ///
    /// Needs `backups.manage`.
    ///
    /// Raise `timeout` for a large instance. Throws ``OwnerRefusal/noBackupDestination``,
    /// ``OwnerRefusal/storeUnavailable``, ``OwnerRefusal/entryUnrestorable(entry:)`` and
    /// ``OwnerRefusal/housekeepingJobRunning`` where a backup is under way.
    public func runBackup(expecting instanceID: String? = nil, timeout: Duration = .seconds(600))
        async throws(MarfaError) -> BackupRun
    {
        let data = try await ownerWrite("POST", "/backups", instanceID: instanceID, timeout: timeout)
        return try connectorParse("a backup", data) { object in
            BackupRun(
                outcome: .init(rawValue: try object.text("outcome")),
                backup: try BackupSummary(object.object("backup")),
                sentBytes: try object.bytes("sent_bytes"), removed: try object.optionalCount("removed") ?? 0,
                unremoved: try object.optionalCount("unremoved") ?? 0, blobsLost: try object.texts("blobs_lost"),
                blobsWaiting: try object.optionalCount("blobs_waiting") ?? 0)
        }
    }

    /// Starts afresh on a disk that replaced the backup folder's disk, where the folder holds no marker for this instance, and forgets the backups and file copies of the old disk.
    ///
    /// Needs `backups.manage`.
    public func adoptBackupFolder(expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout)
        async throws(MarfaError) -> BackupFolderAdoption
    {
        let data = try await ownerWrite("POST", "/backups/folder/adopt", instanceID: instanceID, timeout: timeout)
        return try connectorParse("the adoption of the backup folder", data) { object in
            BackupFolderAdoption(
                storeID: try object.text("store_id"), replacedStoreID: try object.text("replaced_store_id"),
                backupsForgotten: try object.optionalCount("backups_forgotten") ?? 0,
                copiesForgotten: try object.optionalCount("copies_forgotten") ?? 0)
        }
    }

    /// Restores `backup`, which writes into this instance while other writes wait.
    ///
    /// Needs `backups.manage`, and the permissions that adding settings, connectors and types need.
    ///
    /// A server asks the owner to sign in again first: a ``Server`` set up with
    /// ``Server/confirming(from:prefersEphemeralWebBrowserSession:)`` does that, and any other throws
    /// ``MarfaError/confirmationRequired(maxAgeSeconds:message:server:)``, where nothing was restored. A server
    /// reached with an API key throws ``MarfaError/appSignInRequired(message:server:)``.
    ///
    /// With `allowMissingFiles` a backup whose files are absent restores without them, named in
    /// ``RestoreReport/blobsMissing``. Throws ``OwnerRefusal/backupNotFound``, ``OwnerRefusal/backupFilesMissing(blobs:)``
    /// and ``OwnerRefusal/backupPartsMissing(parts:)``.
    public func restoreBackup(
        _ backup: BackupSummary, allowMissingFiles: Bool = false, expecting instanceID: String? = nil,
        timeout: Duration = .seconds(1800)
    ) async throws(MarfaError) -> RestoreReport {
        let data = try await ownerWrite(
            "POST", "/backups/\(Server.segment(backup.instanceID))/\(Server.segment(backup.name))/restore",
            query: allowMissingFiles ? [URLQueryItem(name: "allow_missing_files", value: "true")] : [],
            instanceID: instanceID, timeout: timeout)
        return try connectorParse("a restore", data) { RestoreReport($0) }
    }

    /// Writes an export to `destination`, a file you name, and answers where it was saved, how many bytes it holds and what an archive lacks.
    ///
    /// The export streams to a temporary file and is moved into place only once all of it has arrived, so a
    /// connection that drops leaves `destination` as it was and throws ``MarfaError/network(message:)``. An
    /// archive that ends before its tar trailer counts as dropped.
    ///
    /// `destination` is replaced only by an export that is at least as complete as a backup should be: an archive
    /// whose file list names every file as carried, or an export with no file list. As in the `marfa` command line, a
    /// file is lacking when the list names it in any state but `carried`; with `includingFiles` false that is every
    /// file. An archive that lacks files' bytes (`files` is ``ArchiveFileCheck/lacking(_:)``) or whose file list
    /// cannot be read (``ArchiveFileCheck/unreadable``) leaves `destination` byte for byte as it was, or absent, and is
    /// kept whole as `destination` with `.incomplete` added, which replaces only an earlier file of that name. Where
    /// that name cannot be taken, the archive stays in a temporary file, which the system may remove, so move it.
    /// ``ArchiveExport/savedAt`` says which, so read it, and `files`, before treating the export as a backup. A
    /// cancel before the archive is placed leaves `destination` and any `.incomplete` file as they were.
    ///
    /// Raise `timeout`, which limits the time between bytes, for a slow server. Throws ``OwnerRefusal/enforcementUnreadable`` and
    /// ``OwnerRefusal/entryUnrestorable(entry:)`` for an archive.
    public func exportArchive(
        to destination: URL, format: ArchiveFormat = .archive, filter: ArchiveFilter = ArchiveFilter(),
        includingFiles: Bool = true, timeout: Duration = .seconds(120)
    ) async throws(MarfaError) -> ArchiveExport {
        var query: [URLQueryItem] = [URLQueryItem(name: "format", value: format == .archive ? "archive" : "ndjson")]
        func add(_ name: String, _ value: String?) { if let value { query.append(.init(name: name, value: value)) } }
        add("type", filter.type)
        switch filter.state {
        case nil: break
        case .any?: add("state", "any")
        case .only(let state)?: add("state", state.wireName)
        }
        add("source", filter.source)
        add("occurred_after", filter.occurredAfter.map { ServerDates.text($0) })
        add("occurred_before", filter.occurredBefore.map { ServerDates.text($0) })
        if !includingFiles { add("files", "false") }
        func settle(_ partial: PartialFile, _ bytes: Int64) async throws(MarfaError) -> ArchiveExport {
            let files =
                format == .archive
                ? await Task.detached { ArchiveFileIndex.check(partial.url) }.value : ArchiveFileCheck.noFileList
            if Task.isCancelled { throw .canceled(message: "the export was canceled") }
            switch files {
            case .complete, .noFileList:
                try partial.publish()
                return ArchiveExport(byteCount: bytes, files: files, savedAt: partial.destination)
            case .lacking, .unreadable:
                return ArchiveExport(byteCount: bytes, files: files, savedAt: partial.keepApart())
            }
        }
        return try await download(
            "/export", query: query, accepting: format == .archive ? "application/x-tar" : "application/x-ndjson",
            to: destination, timeout: timeout,
            intact: { tail in format == .ndjson || (tail.count == 1024 && tail.allSatisfy { $0 == 0 }) },
            settle: settle)
    }

    /// Restores the archive in `file`, which writes into this instance while other writes wait.
    ///
    /// The file goes to the server without being read into memory. A sign-in older than fifteen minutes is asked
    /// again as ``restoreBackup(_:allowMissingFiles:expecting:timeout:)`` says. `timeout` limits the time between
    /// bytes. Throws ``OwnerRefusal/linkTaken``, ``OwnerRefusal/sourceHeld(plugin:keyID:)`` and
    /// ``OwnerRefusal/storeUnavailable``.
    public func restoreArchive(
        from file: URL, expecting instanceID: String? = nil, timeout: Duration = .seconds(120)
    ) async throws(MarfaError) -> RestoreReport {
        var headers: [String: String] = [:]
        for (name, value) in try Server.instanceHeaders(instanceID) { headers[name] = value }
        let data = try await upload(
            "POST", "/restore", headers: headers, mediaType: "application/x-tar", from: file, timeout: timeout)
        return try connectorParse("a restore", data) { RestoreReport($0) }
    }
}

extension BackupSummary {
    fileprivate init(_ object: JSONObject) throws {
        self.init(
            name: try object.text("name"), instanceID: try object.text("instance_id"),
            createdAt: try object.date("created_at"), size: try object.bytes("size_bytes"))
    }
}

extension RestoreReport {
    fileprivate init(_ object: JSONObject) {
        func count(_ key: String) -> Int { object.tolerantCount(key) }
        func texts(_ key: String) -> [String] { object.tolerantTexts(key) }
        func levers(_ key: String) -> [EnforcementLever] { texts(key).map(EnforcementLever.init(rawValue:)) }
        let previous = object["previous_instance"]?.object
        self.init(
            imported: count("imported"), duplicates: count("duplicates"), edgesImported: count("edges_imported"),
            edgesSkipped: count("edges_skipped"), edgesSkippedReasons: object.tolerantCounts("edges_skipped_reasons"),
            blobsImported: count("blobs_imported"), entriesSkipped: texts("entries_skipped"),
            lineKindsSkipped: texts("line_kinds_skipped"), blobsMissing: texts("blobs_missing"),
            typesRegistered: count("types_registered"), typesSkipped: count("types_skipped"),
            edgeTypesRegistered: count("edge_types_registered"), edgeTypesSkipped: count("edge_types_skipped"),
            typeIconsAdded: count("type_icons_added"), typeIconsSkipped: count("type_icons_skipped"),
            typeIconsSkippedReasons: object.tolerantCounts("type_icons_skipped_reasons"),
            sourcesAdded: count("sources_added"), sourcesSkipped: count("sources_skipped"),
            sourcesSkippedReasons: object.tolerantCounts("sources_skipped_reasons"),
            pluginsAdded: count("plugins_added"), pluginsSkipped: count("plugins_skipped"),
            settingsAdded: count("settings_added"), settingsSkipped: count("settings_skipped"),
            settingsDropped: texts("settings_dropped"), settingsWithoutReceiver: texts("settings_without_receiver"),
            enforcementAdded: levers("enforcement_added"), enforcementSkipped: levers("enforcement_skipped"),
            typesWithoutWriter: texts("types_without_writer"), connectorStatesAdded: count("connector_states_added"),
            connectorStatesSkipped: count("connector_states_skipped"),
            connectorAgreementsAdded: count("connector_agreements_added"),
            connectorAgreementsSkipped: count("connector_agreements_skipped"),
            connectorMappingsAdded: count("connector_mappings_added"),
            connectorMappingsSkipped: count("connector_mappings_skipped"), appVendorsAdded: count("app_vendors_added"),
            appVendorsSkipped: count("app_vendors_skipped"), rowsImported: count("rows_imported"),
            rowsSkipped: count("rows_skipped"),
            notRestored: (object["not_restored"]?.array ?? []).compactMap { $0.object }.compactMap {
                guard let kind = $0["kind"]?.string else { return nil }
                return NotRestored(kind: .init(rawValue: kind), message: $0["message"]?.string ?? "")
            },
            previousInstance: previous.flatMap { previous in
                previous["instance_id"]?.string.map {
                    PreviousInstance(
                        instanceID: $0, destination: previous["destination"]?.string ?? "",
                        keptByPreviousInstance: previous.tolerantTexts("kept_by_previous_instance"),
                        message: previous["message"]?.string ?? "")
                }
            }, secretsToSet: texts("secrets_to_set"),
            connectorSecretsToSet: (object["connector_secrets_to_set"]?.array ?? []).compactMap { $0.object }.compactMap
            {
                guard let plugin = $0["plugin"]?.string, let name = $0["name"]?.string else { return nil }
                return ConnectorSecret(plugin: plugin, name: name)
            },
            backup: object["backup"]?.object.flatMap { backup in
                guard let name = backup["name"]?.string, let id = backup["instance_id"]?.string else { return nil }
                return BackupSummaryName(name: name, instanceID: id)
            })
    }
}
