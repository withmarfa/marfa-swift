import Foundation
internal import MarfaCore

/// What trashing several items would take, as the server read it.
///
/// Pass it unchanged to ``Items/trash(_:)``; it carries an opaque digest that binds the trash to the state the server
/// previewed.
public struct TrashPreview: Sendable, Hashable {
    /// What the trash takes with one named item.
    public struct Entry: Sendable, Hashable {
        public let id: String
        public let type: String
        /// The version the server read the item at.
        public let version: Int64
        /// Items the key can read that the trash takes with this item: leaves first, at most 100, and never the item itself.
        public let takes: [Taken]
        /// How many items the key can read that the trash takes for this one, the item itself included.
        public let count: UInt64
        /// `takes` was cut at its limit, so it lists only part of what the trash takes.
        public let truncated: Bool
    }

    /// An item the trash takes with a named one.
    public struct Taken: Sendable, Hashable {
        public let id: String
        public let type: String
        public let version: Int64
    }

    /// Each named item once, in the order named.
    public let items: [Entry]
    /// How many distinct items the key can read that the trash would take, including those taken with a named one.
    public let count: UInt64
    let digest: String

    init(_ core: MarfaCore.TrashPreview) {
        items = core.items.map { entry in
            Entry(
                id: entry.id, type: entry.type, version: entry.version,
                takes: entry.takes.map { Taken(id: $0.id, type: $0.type, version: $0.version) },
                count: entry.count, truncated: entry.truncated)
        }
        count = core.count
        digest = core.digest
    }

    var core: MarfaCore.TrashPreview {
        MarfaCore.TrashPreview(
            items: items.map { entry in
                MarfaCore.TrashPreviewItem(
                    id: entry.id, type: entry.type, version: entry.version,
                    takes: entry.takes.map { MarfaCore.TrashTaken(id: $0.id, type: $0.type, version: $0.version) },
                    count: entry.count, truncated: entry.truncated)
            },
            count: count, digest: digest)
    }
}

/// A trash the server accepted.
public struct TrashReport: Sendable, Hashable {
    /// The copy shows the trash: every item it holds that the trash took is in the bin, or as a later event left it.
    ///
    /// When `false` the trash still happened; the copy has not caught up, and the follow or the next catch-up settles it.
    public let settled: Bool
    /// Why the copy has not caught up yet, where ``settled`` is `false`.
    public let behind: String?

    init(_ core: MarfaCore.TrashReport) {
        settled = core.settled
        behind = core.behind
    }
}

extension Items {
    /// Reads what trashing `ids` would take: each item once, what its trash takes with it, and a count.
    ///
    /// Names 1 to 20 distinct items; an ID named twice counts once. None, or more than 20, throws `validation` with the
    /// code `validation_error` before anything is sent. It needs the server: offline it throws `network`, and a copy
    /// with no server throws `noServer`. A reading handle may call it. A preview is never queued; an offline app queues
    /// one ``delete(_:)`` for each item instead.
    public func previewTrash(ids: [String]) async throws -> TrashPreview {
        try await holder.runBlocking { core in TrashPreview(try core.previewTrash(ids: ids)) }
    }

    /// Moves the preview's named items and everything their trash takes to the bin on the server now, all or none.
    ///
    /// Never queued: it needs the server, and an offline app queues ``delete(_:)`` for each item instead. The key needs
    /// write on each named item's type, and a cascade can take items it cannot read, which the preview does not list.
    ///
    /// Refused before anything is sent, with the copy and the queue as they were:
    ///
    /// - `validation` with the code `writes_waiting` while a write to a named or taken item waits (to any item, where
    ///   the preview cut `takes`). Its details list each waiting write's `id` and `item`, and its message names
    ///   ``Queue/drain()``, ``Queue/release(_:)`` or ``Queue/withdraw(_:)`` for each.
    /// - ``MarfaError/itemBeingRemoved(id:message:)`` while a trash or a purge already holds one of the items.
    /// - `readingHandle` for a copy that only reads, and `noServer` for a copy with no server.
    ///
    /// The server refuses with ``MarfaError/trashPlanChanged(message:server:)`` when an item or what it takes changed
    /// since the preview: preview again. A `network` failure after the request went out may follow a trash the server
    /// made, so preview again before trashing again.
    ///
    /// Once the server accepts, the call waits up to five seconds for the copy to take its events;
    /// ``TrashReport/settled`` says whether it did.
    public func trash(_ preview: TrashPreview) async throws -> TrashReport {
        let report = try await holder.runBlocking { core in TrashReport(try core.trashItems(preview: preview.core)) }
        feed.announce(Change(origin: .refreshed(.trashed), itemId: nil, edgeId: nil))
        return report
    }
}
