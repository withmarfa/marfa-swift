#if DEBUG
import Foundation
import MarfaCore
import Synchronization

/// A core that keeps items, edges, types and a queue in memory.
///
/// It runs no Rust, opens no store and reaches no server. What it serves is
/// stated by `FakeCopy`; every other call of the core throws
/// `FakeCopyError.unsupported`.
final class InMemoryCore: CoreProtocol, Sendable {
    enum TagChange {
        case add(String)
        case remove(String)
        case replace([String])
    }

    /// What a write does to the rows, so the rows can be worked out again from
    /// the seed and the writes that were not refused.
    enum Effect {
        case none
        /// A create, with the row as it was made and no tags: each tag is its own write.
        case made(Item, edges: [Edge])
        case edit(
            properties: JsonObject, replacing: Bool, cleared: [String], type: String?, tier: Tier?, sourceId: String?,
            occurredAt: String?)
        case state(ItemState, at: String)
        case tags(TagChange)
        case madeEdge(Edge)
        case editEdge(properties: JsonObject, from: String?, to: String?)
        case removedEdge
    }

    struct Entry {
        var write: QueuedWrite
        var effect = Effect.none
        /// Taken out by a withdraw, so it no longer shows in the rows.
        var withdrawn = false
        var inQueue = true
        /// What later accepted writes cover of this write while it is blocked or dead.
        var covered = Covered()
        /// Whether a drain sent the write: answered by the server or still in flight, as against the queue refusing
        /// it unsent.
        var sent = false
        /// The properties this edit read, when it was based on the version the copy held.
        ///
        /// An edit read at an earlier version has none: its editor may not have seen the row.
        var readProperties: JsonObject?
        /// The item a delete read: the row as the copy showed it when the delete was queued.
        var readItem: Item?
        /// The creation time a sent create's answer must carry before a clear of its time can be sent.
        var owedCreatedAt: String?
        /// The creation time the answer carried, once that create was taken.
        var receiptCreatedAt: String?

        /// Whether the write has no answer, or is blocked or dead: laid over the rows the server holds.
        var isWaiting: Bool {
            switch write.verdict {
            case nil, .blocked?, .dead?: true
            default: false
            }
        }

        /// Whether the server took the write, as an accepted, merged or conflicted answer.
        var written: Bool {
            switch write.verdict {
            case .accepted?, .merged?, .conflicted?: true
            default: false
            }
        }
    }

    struct State {
        var items: [String: Item] = [:]
        var edges: [String: Edge] = [:]
        var edgeOrder: [String: Int] = [:]
        var seedItems: [String: Item] = [:]
        var seedEdges: [String: Edge] = [:]
        var seedEdgeOrder: [String: Int] = [:]
        var givenItemTypes: [String: ItemType] = [:]
        var edgeTypes: [String: EdgeType] = [:]
        var declared: [String: JsonObject] = [:]
        var entries: [Entry] = []
        /// The highest queue number given here, which clearing a write does not give again.
        var queueSeq: Int64 = 0
        /// Items made through the copy, which the core holds as pinned.
        var made: Set<String> = []
        /// A view's settings at each version the fake saw, which a stale change is judged against.
        var viewSettings: [String: [Int64: JsonObject]] = [:]
        /// What a view write answered under its idempotency key, so a retry gets the first answer.
        var viewAnswers: [String: ViewAnswer?] = [:]
        var verdict: @Sendable (QueuedWrite) -> Verdict? = { _ in .accepted }
        /// The items the server holds whatever their create's verdict, as a withdraw's read finds them.
        var landedCreates: Set<String> = []
        /// The creation time a sent create's answer carries, so a clear of its time can be sent. `nil` where the test
        /// has not scripted one.
        var answeredCreatedAt: (@Sendable (QueuedWrite) -> String?)?
    }

    let state: Mutex<State>

    /// The answers an app scripted for the calls that need the Rust core's rules.
    let scripted = Mutex(ScriptedAnswers())
    let folderSettings = Mutex(FolderSettingsScript())
    /// Held for a whole drain, so two never answer the same write.
    let draining = NSLock()

    init(items: [Item], edges: [Edge], itemTypes: [ItemType], edgeTypes: [EdgeType]) {
        var state = State()
        for item in items {
            state.items[item.id] = item
            if item.type == Self.viewType { state.viewSettings[item.id] = [item.version: item.properties] }
        }
        for edge in edges { state.add(edge) }
        (state.seedItems, state.seedEdges, state.seedEdgeOrder) = (state.items, state.edges, state.edgeOrder)
        for type in itemTypes { state.givenItemTypes[type.id] = type }
        for type in edgeTypes { state.edgeTypes[type.id] = type }
        self.state = Mutex(state)
    }

    var writes: [QueuedWrite] { state.withLock { $0.entries.map(\.write) } }

    func chooseVerdicts(_ verdict: @escaping @Sendable (QueuedWrite) -> Verdict?) {
        state.withLock { $0.verdict = verdict }
    }

    func heldHandle() -> Handle { .writer }

    func status() throws -> Status {
        state.withLock { state in
            Status(
                serverOrigin: nil, instanceId: nil, sliceTypes: [], sliceTier: nil, sliceEdgeTypes: [],
                pinned: state.made.filter { state.items[$0] != nil }.sorted {
                    $0.utf8.lexicographicallyPrecedes($1.utf8)
                }, eventCursor: nil,
                hydration: .never, items: UInt64(state.items.count), itemsExpected: nil, itemsListed: nil,
                edges: UInt64(state.edges.count), catalogVersion: nil, syncedAt: nil,
                fileCache: FileCache(
                    setting: .default, budget: nil, held: nil, heldUnreadable: nil, volumeUnreadable: false,
                    backupMarkFailure: nil, attachments: nil))
        }
    }

    // MARK: Reads

    func get(id: String) throws -> Item? {
        state.withLock { state in state.items[id].flatMap { $0.state == .trashed ? nil : $0 } }
    }

    func list(filters: ListFilters, sort: Sort?) throws -> Listing {
        if filters.filter != nil { throw FakeCopyError.unsupported(call: "items.list(filter:)") }
        let order = try Self.order(filters, sort)
        let occurredAfter = try filters.occurredAfter.map(Checks.occurred)
        let occurredBefore = try filters.occurredBefore.map(Checks.occurred)
        let updatedAfter = try filters.updatedAfter.map(Checks.occurred)
        let updatedBefore = try filters.updatedBefore.map(Checks.occurred)
        let listed: [Item] = try state.withLock { state in
            let types = state.resolvedItemTypes()
            let roots = try Self.roots(of: filters.types, in: types)
            let named = try Self.states(of: filters.states, allStates: filters.allStates)
            let bin = Self.listsTheBinAlone(filters)
            let beneath = filters.beneath.map { state.reached(from: $0) }
            var found = state.items.values.filter { item in
                guard Self.admits(item.type, roots, in: types, bin: bin) else { return false }
                if let named, !named.contains(item.state) { return false }
                if let tier = filters.tier, item.tier != tier { return false }
                if let source = filters.source, !item.source.isBytes(source) { return false }
                if let occurredAfter, item.occurredAt <= occurredAfter { return false }
                if let occurredBefore, item.occurredAt >= occurredBefore { return false }
                if let updatedAfter, item.updatedAt < updatedAfter { return false }
                if let updatedBefore, item.updatedAt >= updatedBefore { return false }
                if let beneath, !beneath.contains(item.id) { return false }
                return filters.tags.allSatisfy(item.tags.contains)
            }
            switch order {
            case .named(let field, let direction): found.sort { Self.precedes($0, $1, by: (field, direction)) }
            case .binned(let direction): found.sort { Self.precedes($0, $1, binned: direction) }
            }
            let offset = Int(filters.offset ?? 0)
            guard offset < found.count else { return [] }
            found.removeFirst(offset)
            if let limit = filters.limit { found = Array(found.prefix(Int(limit))) }
            return found
        }
        return Listing(items: listed, completeness: .complete)
    }

    func getItems(ids: [String], includeBin: Bool) throws -> Listing {
        let found: [Item] = state.withLock { state in
            var seen: Set<String> = []
            return ids.compactMap { id in
                guard seen.insert(id).inserted, let item = state.items[id] else { return nil }
                return includeBin || item.state != .trashed ? item : nil
            }
        }
        return Listing(items: found, completeness: .complete)
    }

    func edge(id: String) throws -> Edge? {
        state.withLock { $0.edges[id] }
    }

    func getEdges(ids: [String]) throws -> [Edge] {
        state.withLock { state in
            var seen: Set<String> = []
            return ids.compactMap { id in seen.insert(id).inserted ? state.edges[id] : nil }
        }
    }

    func edgesFrom(id: String) throws -> [Edge] {
        state.withLock { $0.edgesInOrder.filter { $0.fromId == id } }
    }

    func edgesTo(id: String) throws -> [Edge] {
        state.withLock { $0.edgesInOrder.filter { $0.toId == id } }
    }

    func edgesOfType(edgeType: String) throws -> [Edge] {
        state.withLock { $0.edgesInOrder.filter { $0.edgeType == edgeType } }
    }

    /// A type entry of a `types` list: the root it names, and whether it opens the hidden types it reaches.
    struct Root {
        let name: String
        let opensHidden: Bool
    }

    /// A `system.*` or `app.*` type, left out of a local list or search unless the request opens it.
    static func isHidden(_ type: String) -> Bool {
        type.hasPrefix("system.") || type.hasPrefix("app.")
    }

    /// Whether a list names the bin's state alone, which shows hidden items as any other.
    static func listsTheBinAlone(_ filters: ListFilters) -> Bool {
        !filters.allStates && filters.states.map { !$0.isEmpty && $0.allSatisfy { $0 == .trashed } } == true
    }

    /// Whether a row of `type` is read: an entry of the list reaches it, or the list names none, and, unless the bin is
    /// read, a hidden row needs an entry that names its type or a hidden type above it exactly, never as a wildcard.
    static func admits(_ type: String, _ roots: [Root]?, in types: [String: ItemType], bin: Bool = false) -> Bool {
        guard let roots else { return bin || !isHidden(type) }
        return roots.contains { root in
            reaches(type, root.name, in: types) && (bin || !isHidden(type) || root.opensHidden)
        }
    }

    /// The roots a `types` list names, as the core reads one.
    ///
    /// Entries are trimmed, blank ones dropped, repeats removed, and `*` refused. A concrete type the copy's catalog does not hold is refused `unknownType`, as the core
    /// refuses it before it reads anything. `nil` where the list is unset.
    static func roots(of types: [String]?, in held: [String: ItemType]) throws -> [Root]? {
        guard let types else { return nil }
        var entries: [String] = []
        for entry in types.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        where !entry.isEmpty && !entries.contains(entry) {
            entries.append(entry)
        }
        guard !entries.isEmpty else {
            throw Refuse.validation(
                "validation_error", "The type filter names no type. Name a type, or leave the filter out.")
        }
        guard entries.count <= 10 else {
            throw Refuse.validation("validation_error", "Too many types in filter (max 10)")
        }
        return try entries.map { entry in
            guard entry != "*" else {
                throw Refuse.validation("validation_error", "Invalid type identifier: \(entry)")
            }
            let root = try root(of: entry) ?? entry
            guard entry.hasSuffix(".*") || held[entry] != nil else { throw Refuse.unknownTypeInQuery(entry) }
            return Root(name: root, opensHidden: isHidden(entry) && !entry.hasSuffix(".*"))
        }
    }

    /// The states a `states` list names, or `nil` for the active state alone unless `allStates` lifts it.
    static func states(of states: [ItemState]?, allStates: Bool) throws -> Set<ItemState>? {
        switch states {
        case nil: return allStates ? nil : [.active]
        case []?:
            throw Refuse.validation(
                "validation_error", "The state filter names no state. Name a state, or leave the filter out.")
        case _? where allStates:
            throw Refuse.validation(
                "validation_error",
                "The state filter names states beside every state. Name the states, or ask for every state, not both.")
        case let named?: return Set(named)
        }
    }

    static func root(of name: String) throws -> String? {
        guard name != "*" else { return nil }
        guard Declaring.isTypePattern(name) else {
            throw Refuse.validation("validation_error", "Invalid type identifier: \(name)")
        }
        return name.hasSuffix(".*") ? String(name.dropLast(2)) : name
    }

    /// A type reaches `root` by its name or by a declared parent.
    static func reaches(_ type: String, _ root: String, in types: [String: ItemType]) -> Bool {
        var current: String? = type
        var steps = 0
        while let name = current, steps < 64 {
            if name == root || name.hasPrefix(root + ".") { return true }
            current = types[name]?.parent
            steps += 1
        }
        return false
    }

    /// A list's order as the core answers it: the halves a caller left out are the list's own, which beside
    /// `updatedAfter` is the only order it takes.
    private static func order(_ filters: ListFilters, _ sort: Sort?) throws -> Order {
        let resumed = filters.updatedAfter != nil
        let binned = !resumed && !filters.allStates && filters.states == [.trashed]
        let chosen = (
            sort?.field ?? (resumed ? .updatedAt : .createdAt), sort?.direction ?? (resumed ? .ascending : .descending)
        )
        if case .property(let name) = chosen.0,
            name.isEmpty
                || !name.utf8.allSatisfy({ ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5F })
        {
            throw Refuse.validation(
                "validation_error", "Invalid sort property field \"\(name)\"; expected ^[a-z0-9_]+$")
        }
        if resumed && (chosen.0 != .updatedAt || chosen.1 != .ascending) && sort != nil {
            throw Refuse.validation(
                "validation_error", "updated_after orders by updated_at, ascending; leave out sort and direction")
        }
        if binned && sort?.field == nil { return .binned(sort?.direction ?? .descending) }
        return .named(chosen.0, chosen.1)
    }

    /// A list's order: by a field, or by when each row went to the bin, which only a list of the bin alone that
    /// names no field takes.
    enum Order {
        case named(SortField, SortDirection)
        case binned(SortDirection)
    }

    /// The bin's order: when each row went to the bin, else when it last changed, ties by id in the same direction.
    static func precedes(_ lhs: Item, _ rhs: Item, binned direction: SortDirection) -> Bool {
        let left = lhs.trashedAt ?? lhs.updatedAt
        let right = rhs.trashedAt ?? rhs.updatedAt
        let ascending = direction == .ascending
        if left == right { return ascending ? lhs.id < rhs.id : lhs.id > rhs.id }
        return ascending ? left < right : left > right
    }

    static func precedes(_ lhs: Item, _ rhs: Item, by order: (field: SortField, direction: SortDirection))
        -> Bool
    {
        let ascending = order.direction == .ascending
        if case .property(let name) = order.field {
            switch (propertyKey(lhs, name), propertyKey(rhs, name)) {
            case (nil, nil): return lhs.id < rhs.id
            case (nil, _): return false
            case (_, nil): return true
            case (let left?, let right?):
                if left == right { return lhs.id < rhs.id }
                return ascending ? left < right : right < left
            }
        }
        let (left, right): (String, String) =
            switch order.field {
            case .createdAt: (lhs.createdAt, rhs.createdAt)
            case .updatedAt: (lhs.updatedAt, rhs.updatedAt)
            case .occurredAt: (lhs.occurredAt, rhs.occurredAt)
            case .property: ("", "")
            }
        let ordered = left == right ? lhs.id < rhs.id : left < right
        let reversed = left == right ? lhs.id > rhs.id : left > right
        return ascending ? ordered : reversed
    }

    /// What a property sorts by in the core: numbers and booleans (`false` before `true`) as numbers, text by its
    /// bytes after them, and nothing for a missing, null, object or array value.
    enum PropertyKey: Comparable {
        case number(Double)
        case text([UInt8])

        static func < (lhs: PropertyKey, rhs: PropertyKey) -> Bool {
            switch (lhs, rhs) {
            case (.number(let left), .number(let right)): left < right
            case (.number, .text): true
            case (.text, .number): false
            case (.text(let left), .text(let right)): left.lexicographicallyPrecedes(right)
            }
        }
    }

    static func propertyKey(_ item: Item, _ name: String) -> PropertyKey? {
        guard let value = Properties.value(item.properties, name) else { return nil }
        switch value {
        case .integer(let number): return .number(Double(number))
        case .number(let number): return .number(number)
        case .bool(let flag): return .number(flag ? 1 : 0)
        case .string(let text): return .text(Array(text.utf8))
        case .null, .array, .object: return nil
        }
    }
}

extension InMemoryCore.State {
    mutating func add(_ edge: Edge) {
        if edgeOrder[edge.id] == nil { edgeOrder[edge.id] = edgeOrder.count }
        edges[edge.id] = edge
    }

    /// Oldest first.
    var edgesInOrder: [Edge] {
        edges.values.sorted { (edgeOrder[$0.id] ?? 0) < (edgeOrder[$1.id] ?? 0) }
    }

    /// An item and every item it reaches along `parent-of` edges.
    func reached(from id: String) -> Set<String> {
        var seen: Set<String> = [id]
        var queue = [id]
        while let next = queue.popLast() {
            for edge in edges.values where edge.edgeType == "parent-of" && edge.fromId == next {
                if seen.insert(edge.toId).inserted { queue.append(edge.toId) }
            }
        }
        return seen
    }
}
#endif
