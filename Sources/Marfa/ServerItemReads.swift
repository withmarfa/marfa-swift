import Foundation
internal import MarfaCore

/// One page of items the server answered.
public struct ServerItemPage: Sendable, Hashable {
    public let items: [Item]
    /// Pass this as `after` for the next page; `nil` on the last.
    ///
    /// A page can be short, or empty, with more to follow, so stop only when this is `nil`.
    public let next: String?

    public init(items: [Item], next: String?) {
        self.items = items
        self.next = next
    }
}

/// One page of search hits the server answered.
public struct ServerSearchPage: Sendable, Hashable {
    public let hits: [SearchHit]
    /// Pass this as `after` for the next page; `nil` on the last.
    ///
    /// A page can be short, or empty, with more to follow, so stop only when this is `nil`.
    public let next: String?

    public init(hits: [SearchHit], next: String?) {
        self.hits = hits
        self.next = next
    }
}

extension Server {
    /// Lists items on the server itself, for types outside an app's copy, the hidden ones, or before its first
    /// hydration has finished.
    ///
    /// `filters` and `sort` mean what they do for a copy's list. The server decides what it accepts, and answers a
    /// filter, a sort or a cursor it refuses with ``MarfaError/validation(code:message:details:server:)``, and a key
    /// that may not read a type with ``MarfaError/forbidden(code:message:server:)``.
    ///
    /// `filters.offset` has no meaning here, since the server pages by cursor, so it is refused with
    /// ``MarfaError/invalid(message:)`` before a request. Without `filters.limit` the server's default of 50 applies.
    ///
    /// Without `includeHidden` the server leaves out `system.*` and `app.*` items, unless `filters.types` names one.
    /// An item's `title` and `body` are `nil`, since only a copy applies a type's display hints. The server answers
    /// each item's tags with it.
    ///
    /// The server refuses a cursor from a page read in another time zone, so name ``ListFilters/timeZone`` where the
    /// device's can change between pages.
    public func listItems(
        _ filters: ListFilters = ListFilters(), sort: Sort? = nil, after cursor: String? = nil,
        includeHidden: Bool = false, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ServerItemPage {
        guard filters.offset == nil else {
            throw .invalid(message: "the server pages a list by cursor, so a list from it takes no offset")
        }
        var query = try Self.narrowing(
            types: filters.types, states: filters.states, allStates: filters.allStates, tier: filters.tier,
            tags: filters.tags, occurredAfter: filters.occurredAfter, occurredBefore: filters.occurredBefore,
            source: filters.source, updatedAfter: filters.updatedAfter, updatedBefore: filters.updatedBefore,
            filter: filters.filter, timeZone: filters.timeZone, beneath: filters.beneath)
        Self.append(&query, "limit", filters.limit.map(String.init))
        Self.append(&query, sort: sort, cursor: cursor)
        // The item beside its tags, which a flat item does not carry.
        query.append(URLQueryItem(name: "include", value: includeHidden ? "metadata,hidden" : "metadata"))
        let data = try await send("GET", "/items", query: query, timeout: timeout)
        let page: ItemPageWire = try decode(data)
        return ServerItemPage(
            items: try page.data.map { (row) throws(MarfaError) in try item(row.item, tags: row.metadata.tags) },
            next: page.nextCursor)
    }

    /// Searches items on the server itself, best match first unless `sort` names a field.
    ///
    /// `filters` and `sort` are as for ``listItems(_:sort:after:includeHidden:timeout:)``, and a search never matches
    /// the bin. A hit on a table row has ``SearchHit/row`` set, with the row's item. `limit` is 1 to 100, and the server
    /// answers 20 without it.
    ///
    /// The server refuses an empty `text`, one over 500 characters or one with more than 16 words with
    /// ``MarfaError/validation(code:message:details:server:)``, as it refuses a filter or sort it does not take.
    public func searchItems(
        _ text: String, filters: SearchFilters = SearchFilters(), sort: Sort? = nil, after cursor: String? = nil,
        limit: Int? = nil, includeHidden: Bool = false, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ServerSearchPage {
        var query = [URLQueryItem(name: "q", value: text)]
        query += try Self.narrowing(
            types: filters.types, states: filters.states, allStates: filters.allStates, tier: filters.tier,
            tags: filters.tags, occurredAfter: filters.occurredAfter, occurredBefore: filters.occurredBefore,
            source: filters.source, updatedAfter: filters.updatedAfter, updatedBefore: filters.updatedBefore,
            filter: filters.filter, timeZone: filters.timeZone, beneath: filters.beneath)
        Self.append(&query, "limit", limit.map(String.init))
        Self.append(&query, sort: sort, cursor: cursor)
        if includeHidden { query.append(URLQueryItem(name: "include", value: "hidden")) }
        let data = try await send("GET", "/search", query: query, timeout: timeout)
        let page: SearchPageWire = try decode(data)
        return ServerSearchPage(
            hits: try page.data.map { (row) throws(MarfaError) in try hit(row) }, next: page.nextCursor)
    }

    // `nil` leaves the zone out of the request, which a server that doesn't know it then still answers.
    package static func timeZone(_ named: TimeZone?, for filter: String?) throws(MarfaError) -> String? {
        if let named { return named.identifier }
        guard let filter, let expression = try? FilterExpression(decoding: filter), expression.holdsRelativeDate else {
            return nil
        }
        return try deviceTimeZone
    }

    // The core's name and not Foundation's, which can differ where `TZ` is set: a copy counts its days in the core's.
    package static var deviceTimeZone: String {
        get throws(MarfaError) {
            guard let name = deviceZoneName() else {
                throw .invalid(message: "this device's time zone has no name a server takes, so name timeZone")
            }
            return name
        }
    }

    private static func narrowing(
        types: Set<String>?, states: Set<ItemState>?, allStates: Bool, tier: Tier?, tags: [String],
        occurredAfter: String?, occurredBefore: String?, source: String?, updatedAfter: String?,
        updatedBefore: String?, filter: String?, timeZone: TimeZone?, beneath: String?
    ) throws(MarfaError) -> [URLQueryItem] {
        var query: [URLQueryItem] = []
        append(&query, "type", types.map { $0.sorted().joined(separator: ",") })
        var held = ItemState.allCases.filter { states?.contains($0) == true }.map(\.wire)
        if allStates { held.append("any") }
        append(&query, "state", states == nil && !allStates ? nil : held.joined(separator: ","))
        append(&query, "tier", tier.map { $0 == .library ? "library" : "feed" })
        append(&query, "tags", tags.isEmpty ? nil : tags.joined(separator: ","))
        append(&query, "occurred_after", occurredAfter)
        append(&query, "occurred_before", occurredBefore)
        append(&query, "source", source)
        append(&query, "updated_after", updatedAfter)
        append(&query, "updated_before", updatedBefore)
        append(&query, "filter", filter)
        append(&query, "time_zone", try Self.timeZone(timeZone, for: filter))
        append(&query, "beneath", beneath)
        return query
    }

    private static func append(_ query: inout [URLQueryItem], _ name: String, _ value: String?) {
        if let value { query.append(URLQueryItem(name: name, value: value)) }
    }

    private static func append(_ query: inout [URLQueryItem], sort: Sort?, cursor: String?) {
        switch sort?.field {
        case .createdAt?: append(&query, "sort", "created_at")
        case .updatedAt?: append(&query, "sort", "updated_at")
        case .occurredAt?: append(&query, "sort", "occurred_at")
        case .lastActivityAt?: append(&query, "sort", "last_activity_at")
        case .property(let name)?: append(&query, "sort", "properties.\(name)")
        case nil: break
        }
        switch sort?.direction {
        case .ascending?: append(&query, "direction", "asc")
        case .descending?: append(&query, "direction", "desc")
        case nil: break
        }
        append(&query, "cursor", cursor)
    }

    private func item(_ wire: ItemWire, tags: [String]) throws(MarfaError) -> Item {
        let tier = try wire.tier.map { text throws(MarfaError) -> Tier in
            guard let tier = Tier(wire: text) else {
                throw .decoding(message: "\(origin) answered an item with a tier this build does not know")
            }
            return tier
        }
        guard let state = ItemState(wire: wire.state) else {
            throw .decoding(message: "\(origin) answered an item with a state this build does not know")
        }
        return Item(
            id: wire.id, type: wire.type, properties: wire.properties, state: state, tier: tier,
            version: wire.version, schemaVersion: wire.schemaVersion, source: wire.source, sourceId: wire.sourceId,
            occurredAt: wire.occurredAt, createdAt: wire.createdAt, updatedAt: wire.updatedAt,
            lastActivityAt: wire.lastActivityAt, tags: tags,
            captureLatitude: wire.captureLatitude, captureLongitude: wire.captureLongitude,
            trashedAt: wire.trashedAt, restoredAt: wire.restoredAt, readOnly: wire.readOnly ?? false,
            readOnlyReason: wire.readOnlyReason)
    }

    private func hit(_ wire: SearchHitWire) throws(MarfaError) -> SearchHit {
        SearchHit(
            item: try item(wire.item, tags: wire.metadata.tags), score: wire.relevanceScore,
            snippet: wire.snippetHtml ?? "",
            row: wire.row.map { SearchHit.Row(table: $0.table, id: $0.id, column: $0.column) })
    }
}

extension ItemState {
    fileprivate var wire: String {
        switch self {
        case .active: "active"
        case .archived: "archived"
        case .trashed: "trashed"
        case .revoked: "revoked"
        }
    }

    fileprivate init?(wire: String) {
        guard let state = Self.allCases.first(where: { $0.wire == wire }) else { return nil }
        self = state
    }
}

extension Tier {
    fileprivate init?(wire: String) {
        switch wire {
        case "library": self = .library
        case "feed": self = .feed
        default: return nil
        }
    }
}

private struct ItemWire: Decodable {
    let id: String
    let type: String
    let properties: JSONObject
    let state: String
    let tier: String?
    let version: Int64
    let schemaVersion: Int64
    let source: String
    let sourceId: String?
    let readOnly: Bool?
    let readOnlyReason: String?
    let captureLatitude: Double?
    let captureLongitude: Double?
    let occurredAt: String
    let createdAt: String
    let updatedAt: String
    let lastActivityAt: String
    let trashedAt: String?
    let restoredAt: String?
    enum CodingKeys: String, CodingKey {
        case id, type, properties, state, tier, version, source
        case schemaVersion = "schema_version"
        case sourceId = "source_id"
        case readOnly = "read_only"
        case readOnlyReason = "read_only_reason"
        case captureLatitude = "capture_latitude"
        case captureLongitude = "capture_longitude"
        case occurredAt = "occurred_at"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case lastActivityAt = "last_activity_at"
        case trashedAt = "trashed_at"
        case restoredAt = "restored_at"
    }
}

private struct MetadataWire: Decodable {
    let tags: [String]
}

private struct ItemRowWire: Decodable {
    let item: ItemWire
    let metadata: MetadataWire
}

private struct ItemPageWire: Decodable {
    let data: [ItemRowWire]
    let nextCursor: String?
    enum CodingKeys: String, CodingKey {
        case data
        case nextCursor = "next_cursor"
    }
}

private struct SearchHitWire: Decodable {
    struct Row: Decodable {
        let table: String
        let id: String
        let column: String
    }
    let item: ItemWire
    let metadata: MetadataWire
    let relevanceScore: Double
    let snippetHtml: String?
    let row: Row?
    enum CodingKeys: String, CodingKey {
        case item, metadata, row
        case relevanceScore = "relevance_score"
        case snippetHtml = "snippet_html"
    }
}

private struct SearchPageWire: Decodable {
    let data: [SearchHitWire]
    let nextCursor: String?
    enum CodingKeys: String, CodingKey {
        case data
        case nextCursor = "next_cursor"
    }
}
