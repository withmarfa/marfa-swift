import Foundation
internal import MarfaCore

extension Items {
    /// The IDs ``list(_:sort:)`` answers for the same `filters` and `sort`, in its order, without reading any item's
    /// properties or body.
    ///
    /// It refuses what `list` refuses. Read the rows on screen with ``get(_:includingBin:)``.
    public func listIDs(_ filters: ListFilters = ListFilters(), sort: Sort? = nil) async throws -> Rows<String> {
        try await holder.run { core in
            let listed = try core.listIds(filters: filters.core, sort: sort?.core)
            return Rows(listed.ids, completeness: Completeness(listed.completeness))
        }
    }

    /// Which of `ids` ``listIDs(_:sort:)`` answers for the same `filters` and `sort`, in its order, so an app that keeps
    /// a list can follow the items that changed without reading every ID.
    ///
    /// It refuses what `listIDs` refuses, and more than 1,000 IDs. An ID the copy doesn't hold is left out.
    public func listIDs(among ids: [String], _ filters: ListFilters = ListFilters(), sort: Sort? = nil) async throws
        -> ListedAmong
    {
        try await holder.run { core in
            ListedAmong(try core.listIdsAmong(ids: ids, filters: filters.core, sort: sort?.core))
        }
    }

    /// When a list or a search with `filter` next answers differently by the date alone: the next start of a day in
    /// `timeZone`, or in the device's zone when `nil`. `nil` where the filter holds no relative date.
    ///
    /// Ask before you read the list, so that a midnight between the two isn't missed, and again when the device's clock
    /// or time zone changes. A ``LiveList`` and a ``LiveQuery`` do both.
    public func filterChangesAt(_ filter: String, timeZone: TimeZone? = nil) async throws -> Date? {
        try await holder.run { core in
            let next = try core.filterChangesAt(filter: filter, timeZone: timeZone?.identifier)
            return next.flatMap { ItemDate.parse($0)?.date }
        }
    }

    /// As ``filterChangesAt(_:timeZone:)``, for the items and groups of a view.
    ///
    /// Throws `MarfaError.notFound` with the code `not_held` for a view the copy does not hold.
    public func viewChangesAt(_ id: String, timeZone: TimeZone? = nil) async throws -> Date? {
        try await holder.run { core in
            let next = try core.viewChangesAt(id: id, timeZone: timeZone?.identifier)
            return next.flatMap { ItemDate.parse($0)?.date }
        }
    }

    /// Each item the copy holds of `ids`, once each, in the order first named, read from one snapshot.
    ///
    /// An ID the copy doesn't hold is left out, and so is an item in the bin unless `includingBin`. Unlike
    /// ``get(_:)-(String)``, this answers while a hydration fills the copy, and says `.partial`.
    public func get(_ ids: [String], includingBin: Bool = false) async throws -> Rows<Item> {
        try await holder.run { core in try core.getItems(ids: ids, includeBin: includingBin).answer }
    }

    /// What ``links(in:)-(String)`` answers for each item of `ids`, by ID, read against one catalog.
    ///
    /// An item the copy doesn't hold, holds in the bin, or whose stored properties it can't read is left out.
    public func links(in ids: [String]) async throws -> [String: BodyLinks] {
        try await holder.run { core in try core.bodyLinksOf(ids: ids).mapValues(BodyLinks.init) }
    }
}

/// Which of the items named a list holds; ``Items/listIDs(among:_:sort:)`` answers it.
public struct ListedAmong: Sendable, Hashable {
    /// The items named that the list holds, in its order.
    public var ids: [String]
    /// Whether a change to an item named can change whether the list holds one that isn't: a list with a `limit` or an
    /// `offset`, a parent named under `beneath`, or an item named that holds a part, where the filter names `part`.
    ///
    /// When it is `true`, read every ID again. Name only items that changed, because one that didn't can also make it
    /// `true`.
    public var everything: Bool
    /// Whether the copy was whole when it answered.
    public var completeness: Completeness

    public init(ids: [String], everything: Bool = false, completeness: Completeness = .complete) {
        self.ids = ids
        self.everything = everything
        self.completeness = completeness
    }

    init(_ core: MarfaCore.ListedAmong) {
        self.init(ids: core.ids, everything: core.everything, completeness: Completeness(core.completeness))
    }
}

extension Edges {
    /// The edge the copy holds by `id`, at the ends and version it holds now, or `nil`.
    ///
    /// Throws `hydrationIncomplete` until the copy is whole.
    public func get(_ id: String) async throws -> Edge? {
        try await holder.run { core in try core.edge(id: id).map(Edge.init) }
    }

    /// Each edge the copy holds of `ids`, once each, in the order first named; an ID it doesn't hold is left out.
    ///
    /// Throws `hydrationIncomplete` until the copy is whole.
    public func get(_ ids: [String]) async throws -> [Edge] {
        try await holder.run { core in try core.getEdges(ids: ids).map(Edge.init) }
    }
}

extension WorkingCopy {
    /// The items, edges, and held tables that changed since `cursor`, and the cursor to pass next.
    ///
    /// The answer is ``CopyChanges/everything(next:)``, meaning read the whole copy again, with no cursor, with one from
    /// another store, from beyond what the copy recorded or from before a change to the types or a removed edge, or
    /// when more than `most` items, edges or tables changed in any one category.
    ///
    /// An item is named where its row, tags, an edge at either end, its pin or a write queued for it changed. An item
    /// whose body links read differently only because another item changed is not named: reread
    /// ``Items/links(in:)-([String])`` for the rows shown when an answer names an item added, changed or removed.
    ///
    /// Throws `hydrationIncomplete` while a hydration is part way or the copy is stale, and `invalid` for text that
    /// isn't a cursor. Keep the cursor you passed until you have read what the answer names: a read refused
    /// `hydrationIncomplete` meanwhile is made again from it once the copy is whole.
    public func changes(since cursor: ChangeCursor?, most: Int = 1_000) async throws -> CopyChanges {
        try await CopyChanges.read(holder, since: cursor, most: most)
    }
}

/// Where ``WorkingCopy/changes(since:most:)`` starts from; meaningful only to the store that answered it.
///
/// Keep it across launches as its `rawValue`.
public struct ChangeCursor: RawRepresentable, Sendable, Hashable, Codable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }
}

/// What changed in a copy since a ``ChangeCursor``; ``everything(next:)`` can't be read as an empty set of changes.
public enum CopyChanges: Sendable, Hashable {
    /// The changes can't be named one by one: read the whole copy again, then pass `next`.
    case everything(next: ChangeCursor)
    /// Each row that changed: read these again, drop the removed ones, then pass `next`.
    case named(ChangedRows, next: ChangeCursor)

    /// Where the next call starts from, once what this answer names has been read.
    public var next: ChangeCursor {
        switch self {
        case .everything(let next), .named(_, let next): next
        }
    }

    static func read(_ holder: CoreHolder, since cursor: ChangeCursor?, most: Int) async throws -> CopyChanges {
        let changes = try await holder.run { core in
            try core.changesSince(cursor: cursor?.rawValue, most: UInt32(clamping: most))
        }
        let next = ChangeCursor(rawValue: changes.cursor)
        if changes.everything { return .everything(next: next) }
        return .named(
            ChangedRows(
                items: changes.items, removedItems: changes.removedItems, edges: changes.edges,
                removedEdges: changes.removedEdges, tables: changes.tables.map(ChangedTable.init)
            ),
            next: next)
    }
}

/// Changed items and edges by ID, and changed tables by item ID and table name.
public struct ChangedRows: Sendable, Hashable {
    /// Each changed item the copy holds, in the bin or out; one a read leaves out has gone to the bin, unless the
    /// answer is `.partial`.
    public var items: [String]
    /// Each changed item the copy no longer holds.
    public var removedItems: [String]
    /// Each changed edge the copy holds.
    public var edges: [String]
    /// Each changed edge the copy no longer holds.
    public var removedEdges: [String]
    /// Each table held now or before whose state or rows changed, local writes and fills included: read them again.
    public var tables: [ChangedTable]

    public init(
        items: [String] = [], removedItems: [String] = [], edges: [String] = [], removedEdges: [String] = [],
        tables: [ChangedTable] = []
    ) {
        self.items = items
        self.removedItems = removedItems
        self.edges = edges
        self.removedEdges = removedEdges
        self.tables = tables
    }

    /// Nothing changed since the cursor.
    public var isEmpty: Bool {
        items.isEmpty && removedItems.isEmpty && edges.isEmpty && removedEdges.isEmpty && tables.isEmpty
    }
}

/// A tag and the number of active items that carry it.
public struct TagCount: Sendable, Hashable {
    public var tag: String
    public var count: Int

    public init(tag: String, count: Int) {
        self.tag = tag
        self.count = count
    }
}

extension Tags {
    /// Every tag on an active item of a type that is not hidden, with its item count, most carried first and then by
    /// tag in byte order, as the server's tag list answers.
    ///
    /// Read from the copy with no request. While a hydration fills the copy it counts the items that have arrived and
    /// says `.partial`.
    public func counts() async throws -> Rows<TagCount> {
        try await holder.run { core in
            let listed = try core.listTags()
            return Rows(
                listed.tags.map { TagCount(tag: $0.tag, count: Int(clamping: $0.count)) },
                completeness: Completeness(listed.completeness))
        }
    }
}
