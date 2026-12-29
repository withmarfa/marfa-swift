import Foundation
package import MarfaCore

/// An item as the copy holds it.
public struct Item: Sendable, Hashable {
    public var id: String
    public var type: String
    /// In the order the server answers them; empty where `unreadableProperties` is set.
    public var properties: JSONObject
    public var state: ItemState
    public var tier: Tier?
    /// The version to name in an edit of what the copy shows, one of 0 or less included.
    ///
    /// - 0: the item's create waits for an answer.
    /// - Below 0: an edit that may become a conflicted copy waits, and the copy shows its text over the server's item.
    ///   The version is minus the server's, such as -3 over version 3.
    public var version: Int64
    public var schemaVersion: Int64
    public var source: String
    public var sourceId: String?
    public var occurredAt: String
    public var createdAt: String
    public var updatedAt: String
    /// The later of the item's last write and the last change to any of its table rows.
    public var lastActivityAt: String
    public var tags: [String]
    public var captureLatitude: Double?
    public var captureLongitude: Double?
    /// When the item went to the bin; none outside it, and for a row an archive restored to the bin without the time.
    public var trashedAt: String?
    /// When the item was last brought back from the bin; none if it never was.
    ///
    /// Once set, feed expiry leaves the item alone.
    public var restoredAt: String?
    /// Whether a person's connector holds the item read only, as the server last answered it.
    ///
    /// Advice for showing the item as not editable: neither the server nor the copy refuses a write to it. A change to
    /// the connector sends no event, so the value can be older. An item the server has not answered yet holds `false`.
    public var readOnly: Bool
    /// Why the connector that holds the item marked it read only, as the server last answered it; none if it gave none.
    public var readOnlyReason: String?
    /// The text under the type's display-hint title property, or `title`; none where that holds no string.
    public var title: String?
    /// The text under the type's display-hint body property, or `body`; none where that holds no string.
    public var body: String?
    /// Why `properties` is empty where the copy cannot read the item's stored properties; a hydration replaces them.
    public var unreadableProperties: String?

    public init(
        id: String, type: String, properties: JSONObject, state: ItemState, tier: Tier?, version: Int64,
        schemaVersion: Int64, source: String, sourceId: String?, occurredAt: String, createdAt: String,
        updatedAt: String, lastActivityAt: String? = nil, tags: [String], captureLatitude: Double? = nil,
        captureLongitude: Double? = nil, trashedAt: String? = nil, restoredAt: String? = nil, readOnly: Bool = false,
        readOnlyReason: String? = nil, title: String? = nil,
        body: String? = nil, unreadableProperties: String? = nil
    ) {
        self.id = id
        self.type = type
        self.properties = properties
        self.state = state
        self.tier = tier
        self.version = version
        self.schemaVersion = schemaVersion
        self.source = source
        self.sourceId = sourceId
        self.occurredAt = occurredAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastActivityAt = lastActivityAt ?? updatedAt
        self.tags = tags
        self.captureLatitude = captureLatitude
        self.captureLongitude = captureLongitude
        self.trashedAt = trashedAt
        self.restoredAt = restoredAt
        self.readOnly = readOnly
        self.readOnlyReason = readOnlyReason
        self.title = title
        self.body = body
        self.unreadableProperties = unreadableProperties
    }

    package init(_ core: MarfaCore.Item) {
        id = core.id
        type = core.type
        properties = JSONObject(core.properties)
        state = ItemState(core.state)
        tier = core.tier.map(Tier.init)
        version = core.version
        schemaVersion = core.schemaVersion
        source = core.source
        sourceId = core.sourceId
        occurredAt = core.occurredAt
        createdAt = core.createdAt
        updatedAt = core.updatedAt
        lastActivityAt = core.lastActivityAt
        tags = core.tags
        captureLatitude = core.captureLatitude
        captureLongitude = core.captureLongitude
        trashedAt = core.trashedAt
        restoredAt = core.restoredAt
        readOnly = core.readOnly
        readOnlyReason = core.readOnlyReason
        title = core.title
        body = core.body
        unreadableProperties = core.unreadableProperties
    }

    package var core: MarfaCore.Item {
        MarfaCore.Item(
            id: id,
            type: type,
            properties: properties.core,
            state: state.core,
            tier: tier.map(\.core),
            version: version,
            schemaVersion: schemaVersion,
            source: source,
            sourceId: sourceId,
            occurredAt: occurredAt,
            createdAt: createdAt,
            updatedAt: updatedAt,
            lastActivityAt: lastActivityAt,
            tags: tags,
            captureLatitude: captureLatitude,
            captureLongitude: captureLongitude,
            trashedAt: trashedAt,
            restoredAt: restoredAt,
            readOnly: readOnly,
            title: title,
            body: body,
            unreadableProperties: unreadableProperties,
            readOnlyReason: readOnlyReason
        )
    }
}

/// An edge as the copy holds it.
public struct Edge: Sendable, Hashable {
    public var id: String
    public var fromId: String
    public var toId: String
    public var edgeType: String
    public var properties: JSONObject
    public var version: Int64
    public var createdAt: String
    public var updatedAt: String
    /// Why `properties` is empty where the copy holds the edge but cannot read its stored properties.
    public var unreadableProperties: String?

    public init(
        id: String, fromId: String, toId: String, edgeType: String, properties: JSONObject, version: Int64,
        createdAt: String, updatedAt: String, unreadableProperties: String? = nil
    ) {
        self.id = id
        self.fromId = fromId
        self.toId = toId
        self.edgeType = edgeType
        self.properties = properties
        self.version = version
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.unreadableProperties = unreadableProperties
    }

    package init(_ core: MarfaCore.Edge) {
        id = core.id
        fromId = core.fromId
        toId = core.toId
        edgeType = core.edgeType
        properties = JSONObject(core.properties)
        version = core.version
        createdAt = core.createdAt
        updatedAt = core.updatedAt
        unreadableProperties = core.unreadableProperties
    }

    package var core: MarfaCore.Edge {
        MarfaCore.Edge(
            id: id,
            fromId: fromId,
            toId: toId,
            edgeType: edgeType,
            properties: properties.core,
            version: version,
            createdAt: createdAt,
            updatedAt: updatedAt,
            unreadableProperties: unreadableProperties
        )
    }
}

/// One page of an item's edges of chosen types, from ``Edges/from(_:types:limit:after:)`` or
/// ``Edges/to(_:types:limit:after:)``.
public struct EdgePage: Sendable, Hashable {
    public var edges: [Edge]
    /// Every edge of those types the copy holds at that end of the item, whatever the page.
    public var total: UInt64
    /// Where the next page starts; none on the last.
    public var nextCursor: String?

    public init(edges: [Edge], total: UInt64, nextCursor: String?) {
        self.edges = edges
        self.total = total
        self.nextCursor = nextCursor
    }

    package init(_ core: MarfaCore.EdgePage) {
        edges = core.edges.map(Edge.init)
        total = core.total
        nextCursor = core.nextCursor
    }
}

/// A create, before it is queued.
public struct Draft: Sendable, Hashable {
    public var type: String
    public var properties: JSONObject
    /// Each queued as a write of its own, waiting on the create.
    public var tags: [String]
    public var tier: Tier?
    /// The state to create it in; none is active. `revoked` is refused.
    public var state: ItemState?
    public var id: String?
    public var source: String?
    public var sourceId: String?
    public var occurredAt: String?
    /// Where it was captured, in degrees; both or neither.
    public var captureLatitude: Double?
    public var captureLongitude: Double?
    /// Edge type to the ids of the items it points at.
    ///
    /// Sent with the create as one write: if the server refuses any edge, it makes none and the create stays queued as
    /// refused.
    ///
    /// Where `sourceId` names an item the server holds, each list replaces the item's edges of its type, but an edge the
    /// copy did not show when the create was queued stays. Of a type that lets an item hold one edge, such an edge to
    /// another item makes the server refuse the create `version_conflict`.
    public var edges: [String: [String]]
    /// The version this create is conditional on where its natural key resolves a row the server holds.
    public var baseVersion: Int64?

    public init(
        type: String, properties: JSONObject = [:], tags: [String] = [], tier: Tier? = nil, state: ItemState? = nil,
        id: String? = nil, source: String? = nil, sourceId: String? = nil, occurredAt: String? = nil,
        captureLatitude: Double? = nil, captureLongitude: Double? = nil, edges: [String: [String]] = [:],
        baseVersion: Int64? = nil
    ) {
        self.type = type
        self.properties = properties
        self.tags = tags
        self.tier = tier
        self.state = state
        self.id = id
        self.source = source
        self.sourceId = sourceId
        self.occurredAt = occurredAt
        self.captureLatitude = captureLatitude
        self.captureLongitude = captureLongitude
        self.edges = edges
        self.baseVersion = baseVersion
    }

    package init(_ core: MarfaCore.Draft) {
        type = core.type
        properties = JSONObject(core.properties)
        tags = core.tags
        tier = core.tier.map(Tier.init)
        state = core.state.map(ItemState.init)
        id = core.id
        source = core.source
        sourceId = core.sourceId
        occurredAt = core.occurredAt
        captureLatitude = core.captureLatitude
        captureLongitude = core.captureLongitude
        edges = core.edges
        baseVersion = core.baseVersion
    }

    package var core: MarfaCore.Draft {
        MarfaCore.Draft(
            type: type,
            properties: properties.core,
            tags: tags,
            tier: tier.map(\.core),
            state: state.map(\.core),
            id: id,
            source: source,
            sourceId: sourceId,
            occurredAt: occurredAt,
            captureLatitude: captureLatitude,
            captureLongitude: captureLongitude,
            edges: edges,
            baseVersion: baseVersion
        )
    }
}

/// A change to an item, and the version it was read at.
public struct Edit: Sendable, Hashable {
    /// Whole field values; a device never merges inside a field.
    ///
    /// Unless `replaceProperties` is set, each property given replaces its value and the rest stay. A `null` clears
    /// nothing: the server drops it, and so does the copy. To remove a property, name it in `clearProperties`.
    public var properties: JSONObject
    /// The properties are the item's whole properties: one left out is cleared.
    ///
    /// Sent at a version older than the one the copy holds, through ``Items/updateAsRead(_:_:)``, it is merged as a
    /// merge is.
    public var replaceProperties: Bool
    /// The properties to remove from the item, leaving every other, one the app cannot read included.
    ///
    /// A name also in `properties`, an empty name, or a field the item's type requires is refused before anything is
    /// queued.
    public var clearProperties: Set<String>
    public var baseVersion: Int64
    /// The natural key to move the row to.
    public var sourceId: String?
    /// The type to move the row to, sent as the server's retype.
    ///
    /// The properties it ends up with are held to that type.
    public var type: String?
    public var tier: Tier?
    /// When the item's content happened.
    public var occurredAt: String?
    /// Gives the item no time of its own again, so it is its creation time.
    ///
    /// Refused beside `occurredAt`.
    public var clearOccurredAt: Bool
    /// The server refuses the change, merging none of it, where the item has moved past `baseVersion`.
    ///
    /// Use it for a change a person made to what they saw, where a merge onto a later version would act on something
    /// they never saw.
    /// - The queued write is refused with the reason `version_conflict` and not sent again; the copy shows the item as
    ///   the server holds it.
    /// - A `baseVersion` older than the copy holds throws ``MarfaError/versionConflict(message:server:)`` and queues
    ///   nothing, through ``Items/updateAsRead(_:_:)`` too, except `0` read behind this copy's own create that the
    ///   server has yet to answer.
    public var exact: Bool

    public init(
        properties: JSONObject = [:], replaceProperties: Bool = false, clearProperties: Set<String> = [],
        baseVersion: Int64, sourceId: String? = nil, type: String? = nil, tier: Tier? = nil, occurredAt: String? = nil,
        clearOccurredAt: Bool = false, exact: Bool = false
    ) {
        self.properties = properties
        self.replaceProperties = replaceProperties
        self.clearProperties = clearProperties
        self.baseVersion = baseVersion
        self.sourceId = sourceId
        self.type = type
        self.tier = tier
        self.occurredAt = occurredAt
        self.clearOccurredAt = clearOccurredAt
        self.exact = exact
    }

    package init(_ core: MarfaCore.Edit) {
        properties = JSONObject(core.properties)
        replaceProperties = core.replaceProperties
        clearProperties = Set(core.clearProperties)
        baseVersion = core.baseVersion
        sourceId = core.sourceId
        type = core.type
        tier = core.tier.map(Tier.init)
        occurredAt = core.occurredAt
        clearOccurredAt = core.clearOccurredAt
        exact = core.exact
    }

    package var core: MarfaCore.Edit {
        MarfaCore.Edit(
            properties: properties.core,
            replaceProperties: replaceProperties,
            // Sorted, so one edit always sends the same body.
            clearProperties: clearProperties.sorted(),
            baseVersion: baseVersion,
            sourceId: sourceId,
            type: type,
            tier: tier.map(\.core),
            occurredAt: occurredAt,
            clearOccurredAt: clearOccurredAt,
            exact: exact
        )
    }
}

/// With `state` unset, a list answers active items only; `allStates` lifts that.
///
/// A named `state` beside `allStates` is refused `validation_error`.
///
/// A `status_group` term in `filter` takes a ``StatusGroup`` raw value with `eq` and `neq`, and none with `exists`
/// and `not_exists`. An item whose type has no status field, or that holds no word or one its type does not declare,
/// is in no group, so only `not_exists` selects it.
public struct ListFilters: Sendable, Hashable {
    /// The types to answer, each with its subtree: up to ten. `nil` narrows nothing.
    ///
    /// An empty set, more than ten types, or a type the copy does not hold is refused, as `unknownType` or
    /// `validation_error`.
    public var types: Set<String>?
    /// The states to answer. `nil` is the active state alone, unless `allStates` is set.
    ///
    /// An empty set is refused `validation_error`, and so is a set beside `allStates`. `[.trashed]` lists the bin
    /// from the copy, newest first unless a sort names a field.
    public var states: Set<ItemState>?
    public var allStates: Bool
    public var tier: Tier?
    public var tags: [String]
    public var occurredAfter: String?
    public var occurredBefore: String?
    public var source: String?
    /// Inclusive lower bound on the time the item was last changed.
    ///
    /// The list is then ordered by that time and id, oldest first; a `sort` whose field or direction names another
    /// order is refused `validation_error`.
    public var updatedAfter: String?
    /// Exclusive upper bound on the time the item was last changed.
    public var updatedBefore: String?
    /// An expression in the server's listing grammar, refused `validation_error` where the server refuses it.
    ///
    /// A `backref` condition is answered where the copy holds that edge type whole, and refused `invalid` where it
    /// does not.
    public var filter: String?
    /// The zone whose today a relative date in `filter` counts from, or the device's when `nil`.
    ///
    /// A zone with no IANA name, such as one made from an offset, is refused `invalid`. So is a server read of a
    /// relative date where this is `nil` and the device's zone has none.
    public var timeZone: TimeZone?
    /// An item id: that item and every item it reaches along `parent-of` edges, as far as the copy holds them.
    public var beneath: String?
    public var limit: UInt32?
    public var offset: UInt32?

    public init(
        types: Set<String>? = nil, states: Set<ItemState>? = nil, allStates: Bool = false, tier: Tier? = nil,
        tags: [String] = [],
        occurredAfter: String? = nil, occurredBefore: String? = nil, source: String? = nil, updatedAfter: String? = nil,
        updatedBefore: String? = nil, filter: String? = nil, timeZone: TimeZone? = nil, beneath: String? = nil,
        limit: UInt32? = nil, offset: UInt32? = nil
    ) {
        self.types = types
        self.states = states
        self.allStates = allStates
        self.tier = tier
        self.tags = tags
        self.occurredAfter = occurredAfter
        self.occurredBefore = occurredBefore
        self.source = source
        self.updatedAfter = updatedAfter
        self.updatedBefore = updatedBefore
        self.filter = filter
        self.timeZone = timeZone
        self.beneath = beneath
        self.limit = limit
        self.offset = offset
    }

    package init(_ core: MarfaCore.ListFilters) {
        types = core.types.map(Set.init)
        states = core.states.map { Set($0.map(ItemState.init)) }
        allStates = core.allStates
        tier = core.tier.map(Tier.init)
        tags = core.tags
        occurredAfter = core.occurredAfter
        occurredBefore = core.occurredBefore
        source = core.source
        updatedAfter = core.updatedAfter
        updatedBefore = core.updatedBefore
        filter = core.filter
        timeZone = core.timeZone.flatMap(TimeZone.init(identifier:))
        beneath = core.beneath
        limit = core.limit
        offset = core.offset
    }

    package var core: MarfaCore.ListFilters {
        MarfaCore.ListFilters(
            types: types?.sorted(),
            states: states.map { held in ItemState.allCases.filter(held.contains).map(\.core) },
            allStates: allStates,
            tier: tier.map(\.core),
            tags: tags,
            occurredAfter: occurredAfter,
            occurredBefore: occurredBefore,
            source: source,
            updatedAfter: updatedAfter,
            updatedBefore: updatedBefore,
            filter: filter,
            timeZone: timeZone?.identifier,
            beneath: beneath,
            limit: limit,
            offset: offset
        )
    }
}

/// A search narrowed by type, state, tag and time.
///
/// `types`, `states` and `allStates` work as in ``ListFilters``, except that a search never matches the bin, even
/// where `states` names it. Every tag given must be present.
public struct SearchFilters: Sendable, Hashable {
    public var types: Set<String>?
    public var states: Set<ItemState>?
    public var allStates: Bool
    /// One tier; none answers both.
    public var tier: Tier?
    public var tags: [String]
    /// Exclusive lower bound on the item's own time; either end alone works.
    public var occurredAfter: String?
    /// Exclusive upper bound on the item's own time.
    public var occurredBefore: String?
    /// Only the items stamped with exactly this source, compared case sensitively.
    ///
    /// A blank source is refused `validation_error`.
    public var source: String?
    /// Inclusive lower bound on the time the item was last changed; either end alone works.
    ///
    /// The hits stay in the order of their rank.
    public var updatedAfter: String?
    /// Exclusive upper bound on the time the item was last changed.
    public var updatedBefore: String?
    /// As in ``ListFilters/filter``.
    public var filter: String?
    /// As in ``ListFilters/timeZone``.
    public var timeZone: TimeZone?
    /// As in ``ListFilters/beneath``.
    public var beneath: String?

    public init(
        types: Set<String>? = nil, states: Set<ItemState>? = nil, allStates: Bool = false, tier: Tier? = nil,
        tags: [String] = [],
        occurredAfter: String? = nil, occurredBefore: String? = nil, source: String? = nil,
        updatedAfter: String? = nil, updatedBefore: String? = nil, filter: String? = nil, timeZone: TimeZone? = nil,
        beneath: String? = nil
    ) {
        self.types = types
        self.states = states
        self.allStates = allStates
        self.tier = tier
        self.tags = tags
        self.occurredAfter = occurredAfter
        self.occurredBefore = occurredBefore
        self.source = source
        self.updatedAfter = updatedAfter
        self.updatedBefore = updatedBefore
        self.filter = filter
        self.timeZone = timeZone
        self.beneath = beneath
    }

    package init(_ core: MarfaCore.SearchFilters) {
        types = core.types.map(Set.init)
        states = core.states.map { Set($0.map(ItemState.init)) }
        allStates = core.allStates
        tier = core.tier.map(Tier.init)
        tags = core.tags
        occurredAfter = core.occurredAfter
        occurredBefore = core.occurredBefore
        source = core.source
        updatedAfter = core.updatedAfter
        updatedBefore = core.updatedBefore
        filter = core.filter
        timeZone = core.timeZone.flatMap(TimeZone.init(identifier:))
        beneath = core.beneath
    }

    package var core: MarfaCore.SearchFilters {
        MarfaCore.SearchFilters(
            types: types?.sorted(),
            states: states.map { held in ItemState.allCases.filter(held.contains).map(\.core) },
            allStates: allStates,
            tier: tier.map(\.core),
            tags: tags,
            source: source,
            occurredAfter: occurredAfter,
            occurredBefore: occurredBefore,
            updatedAfter: updatedAfter,
            updatedBefore: updatedBefore,
            filter: filter,
            timeZone: timeZone?.identifier,
            beneath: beneath
        )
    }
}

/// A hit of a search, with the item it found.
public struct SearchHit: Sendable, Hashable {
    public var item: Item
    /// Higher is a better match.
    public var score: Double
    /// An excerpt as HTML: the text escaped and each match in `<mark>` tags.
    public var snippet: String
    /// The table row that matched, where the hit is on a row rather than the item's own text; the item is the row's.
    ///
    /// Only ``Server/searchItems(_:filters:sort:after:limit:includeHidden:timeout:)`` sets it.
    public var row: Row?

    /// A row of an item's table.
    public struct Row: Sendable, Hashable {
        public var table: String
        public var id: String
        /// The searchable column the snippet is drawn from.
        public var column: String

        public init(table: String, id: String, column: String) {
            self.table = table
            self.id = id
            self.column = column
        }
    }

    public init(item: Item, score: Double, snippet: String, row: Row? = nil) {
        self.item = item
        self.score = score
        self.snippet = snippet
        self.row = row
    }

    package init(_ core: MarfaCore.SearchHit) {
        item = Item(core.item)
        score = core.score
        snippet = core.snippet
    }

    package var core: MarfaCore.SearchHit {
        MarfaCore.SearchHit(
            item: item.core,
            score: score,
            snippet: snippet
        )
    }
}

/// One page of the server's bin.
public struct BinPage: Sendable, Hashable {
    public var items: [Item]
    /// Where the next page starts; none on the last.
    public var nextCursor: String?

    public init(items: [Item], nextCursor: String?) {
        self.items = items
        self.nextCursor = nextCursor
    }

    package init(_ core: MarfaCore.BinPage) {
        items = core.items.map(Item.init)
        nextCursor = core.nextCursor
    }

    package var core: MarfaCore.BinPage {
        MarfaCore.BinPage(
            items: items.map(\.core),
            nextCursor: nextCursor
        )
    }
}

/// What one group of a view holds: its `key` and how many items are in it.
///
/// The key is the value the view groups by: a string, number or boolean, a bucket's first date as `YYYY-MM-DD`, an
/// item id for an edge group, or `null` for the items that have none. An item with two tags is in both tag groups.
public struct ViewGroup: Sendable, Hashable {
    public var key: JSONValue
    public var count: UInt64

    public init(key: JSONValue, count: UInt64) {
        self.key = key
        self.count = count
    }

    package init(_ core: MarfaCore.ViewGroup) {
        key = JSONValue(core.key)
        count = core.count
    }

    package var core: MarfaCore.ViewGroup {
        MarfaCore.ViewGroup(
            key: key.core,
            count: count
        )
    }
}

/// The cache of fetched files: its budget, the bytes held and the attachments kept outside the budget.
public struct FileCache: Sendable, Hashable {
    public var setting: FileBudget
    /// The budget in force, in bytes; none while every file fetched is kept.
    public var budget: UInt64?
    /// The bytes of the files kept now; none where the cache could not be read.
    public var held: UInt64?
    /// Why `held` is unknown; none when it is known.
    public var heldUnreadable: String?
    /// The bytes ``Blobs/removeFetchedFiles()`` would remove now; none where the cache or the queue could not be read.
    ///
    /// Show it beside that action. `held` also counts attachments, waiting uploads, files being read and partial files.
    public var removable: UInt64?
    /// The default budget is 2 GiB because the disk could not be read.
    public var volumeUnreadable: Bool
    /// Why the files fetched last could not be kept out of backups; none once a fetched file is marked.
    public var backupMarkFailure: String?
    /// The files attached to items the copy holds, which stay on the device outside the budget; none from the start
    /// of a hydration until one completes, for a folder's copy, and where the cache could not be read.
    public var attachments: KeptAttachments?

    public init(
        setting: FileBudget, budget: UInt64?, held: UInt64?, heldUnreadable: String?, removable: UInt64? = nil,
        volumeUnreadable: Bool, backupMarkFailure: String?, attachments: KeptAttachments?
    ) {
        self.setting = setting
        self.budget = budget
        self.held = held
        self.heldUnreadable = heldUnreadable
        self.removable = removable
        self.volumeUnreadable = volumeUnreadable
        self.backupMarkFailure = backupMarkFailure
        self.attachments = attachments
    }

    package init(_ core: MarfaCore.FileCache) {
        setting = FileBudget(core.setting)
        budget = core.budget
        held = core.held
        heldUnreadable = core.heldUnreadable
        removable = core.removable
        volumeUnreadable = core.volumeUnreadable
        backupMarkFailure = core.backupMarkFailure
        attachments = core.attachments.map(KeptAttachments.init)
    }

    package var core: MarfaCore.FileCache {
        MarfaCore.FileCache(
            setting: setting.core,
            budget: budget,
            held: held,
            heldUnreadable: heldUnreadable,
            removable: removable,
            volumeUnreadable: volumeUnreadable,
            backupMarkFailure: backupMarkFailure,
            attachments: attachments.map(\.core)
        )
    }
}

/// The files attached to items the copy holds, which stay on the device outside the file budget.
public struct KeptAttachments: Sendable, Hashable {
    /// The file items whose bytes the cache holds whole.
    public var held: UInt64
    /// Their bytes, counted once for files that share them.
    public var heldBytes: UInt64
    public var partialBytes: UInt64
    public var notHeld: UInt64
    /// The bytes they state, counted once for files that share them.
    public var notHeldBytes: UInt64
    public var notHeldByReason: [NotHeldAttachments]

    public init(
        held: UInt64, heldBytes: UInt64, partialBytes: UInt64, notHeld: UInt64, notHeldBytes: UInt64,
        notHeldByReason: [NotHeldAttachments]
    ) {
        self.held = held
        self.heldBytes = heldBytes
        self.partialBytes = partialBytes
        self.notHeld = notHeld
        self.notHeldBytes = notHeldBytes
        self.notHeldByReason = notHeldByReason
    }

    package init(_ core: MarfaCore.Attachments) {
        held = core.held
        heldBytes = core.heldBytes
        partialBytes = core.partialBytes
        notHeld = core.notHeld
        notHeldBytes = core.notHeldBytes
        notHeldByReason = core.notHeldByReason.map(NotHeldAttachments.init)
    }

    package var core: MarfaCore.Attachments {
        MarfaCore.Attachments(
            held: held,
            heldBytes: heldBytes,
            partialBytes: partialBytes,
            notHeld: notHeld,
            notHeldBytes: notHeldBytes,
            notHeldByReason: notHeldByReason.map(\.core)
        )
    }
}

/// The attachments whose bytes are not held for one reason, with the bytes they state.
public struct NotHeldAttachments: Sendable, Hashable {
    public var reason: NotHeldReason
    public var attachments: UInt64
    /// The bytes they state, counted once for files that share them.
    public var bytes: UInt64
    /// How many of them state no size, so add nothing to `bytes`.
    public var unstated: UInt64

    public init(reason: NotHeldReason, attachments: UInt64, bytes: UInt64, unstated: UInt64) {
        self.reason = reason
        self.attachments = attachments
        self.bytes = bytes
        self.unstated = unstated
    }

    package init(_ core: MarfaCore.NotHeld) {
        reason = NotHeldReason(core.reason)
        attachments = core.attachments
        bytes = core.bytes
        unstated = core.unstated
    }

    package var core: MarfaCore.NotHeld {
        MarfaCore.NotHeld(
            reason: reason.core,
            attachments: attachments,
            bytes: bytes,
            unstated: unstated
        )
    }
}

/// What a fetch of the attachments did.
public struct KeptFetch: Sendable, Hashable {
    /// The files whose bytes it fetched, counted once for files that share them.
    public var fetched: UInt64
    public var fetchedBytes: UInt64
    public var attachments: KeptAttachments?

    public init(fetched: UInt64, fetchedBytes: UInt64, attachments: KeptAttachments?) {
        self.fetched = fetched
        self.fetchedBytes = fetchedBytes
        self.attachments = attachments
    }

    package init(_ core: MarfaCore.KeptFetch) {
        fetched = core.fetched
        fetchedBytes = core.fetchedBytes
        attachments = core.attachments.map(KeptAttachments.init)
    }

    package var core: MarfaCore.KeptFetch {
        MarfaCore.KeptFetch(
            fetched: fetched,
            fetchedBytes: fetchedBytes,
            attachments: attachments.map(\.core)
        )
    }
}

/// The tier an item is in: `library` for lasting material, `feed` for an incoming stream.
public enum Tier: Sendable, Hashable, CaseIterable {
    case library
    case feed

    package init(_ core: MarfaCore.Tier) {
        switch core {
        case .library: self = .library
        case .feed: self = .feed
        }
    }

    package var core: MarfaCore.Tier {
        switch self {
        case .library: .library
        case .feed: .feed
        }
    }
}

/// Where an item is in its life: `active`, `archived`, `trashed` or `revoked`.
public enum ItemState: Sendable, Hashable, CaseIterable {
    case active
    case archived
    case trashed
    case revoked

    package init(_ core: MarfaCore.ItemState) {
        switch core {
        case .active: self = .active
        case .archived: self = .archived
        case .trashed: self = .trashed
        case .revoked: self = .revoked
        }
    }

    package var core: MarfaCore.ItemState {
        switch self {
        case .active: .active
        case .archived: .archived
        case .trashed: .trashed
        case .revoked: .revoked
        }
    }
}

/// Whether a read came from a whole copy, from one a hydration is still filling (`.partial`), or from a stale one
/// (``Hydration/stale``), whose rows may have since changed or gone on the server.
public enum Completeness: Sendable, Hashable, CaseIterable {
    case complete
    case partial
    case stale

    package init(_ core: MarfaCore.Completeness) {
        switch core {
        case .complete: self = .complete
        case .partial: self = .partial
        case .stale: self = .stale
        }
    }

    package var core: MarfaCore.Completeness {
        switch self {
        case .complete: .complete
        case .partial: .partial
        case .stale: .stale
        }
    }
}

/// How the cache of fetched files chooses its budget.
public enum FileBudget: Sendable, Hashable {
    /// Sized to the volume, never below 256 MiB; 2 GiB where the volume's size cannot be read.
    case `default`
    case bytes(bytes: UInt64)
    /// No budget: every file fetched stays.
    case keepAll

    package init(_ core: MarfaCore.FileBudget) {
        switch core {
        case .default: self = .`default`
        case .bytes(let bytes): self = .bytes(bytes: bytes)
        case .keepAll: self = .keepAll
        }
    }

    package var core: MarfaCore.FileBudget {
        switch self {
        case .`default`: .`default`
        case .bytes(let bytes): .bytes(bytes: bytes)
        case .keepAll: .keepAll
        }
    }
}

/// Why an attachment's bytes are not held.
public enum NotHeldReason: Sendable, Hashable, CaseIterable {
    /// No fetch of them has been asked for since they became an attachment.
    case notFetched
    /// The volume had no room for them.
    case noRoom
    /// The server, or the link it gave, could not be reached, or the link stopped sending part way.
    case unreachable
    /// The server asked for a wait longer than a fetch of attachments makes.
    case rateLimited
    /// The server holds no bytes by that hash.
    case absent
    /// The fetch failed otherwise.
    case failed
    /// The edge is held but its file item is not.
    case notInCopy

    package init(_ core: MarfaCore.NotHeldReason) {
        switch core {
        case .notFetched: self = .notFetched
        case .noRoom: self = .noRoom
        case .unreachable: self = .unreachable
        case .rateLimited: self = .rateLimited
        case .absent: self = .absent
        case .failed: self = .failed
        case .notInCopy: self = .notInCopy
        }
    }

    package var core: MarfaCore.NotHeldReason {
        switch self {
        case .notFetched: .notFetched
        case .noRoom: .noRoom
        case .unreachable: .unreachable
        case .rateLimited: .rateLimited
        case .absent: .absent
        case .failed: .failed
        case .notInCopy: .notInCopy
        }
    }
}
