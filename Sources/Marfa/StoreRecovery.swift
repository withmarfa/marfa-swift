import Foundation
internal import MarfaCore

/// A write the server has not taken, read from a store.
public struct UnsentWrite: Sendable, Hashable {
    public var id: String
    /// The kind as the store names it, possibly one this build does not know.
    public var kind: String
    public var itemId: String?
    public var body: String
    /// As the store recorded it, possibly a value this build does not know.
    public var verdict: String?

    public init(id: String, kind: String, itemId: String? = nil, body: String, verdict: String? = nil) {
        self.id = id
        self.kind = kind
        self.itemId = itemId
        self.body = body
        self.verdict = verdict
    }

    init(_ core: MarfaCore.UnsentWrite) {
        self.init(id: core.id, kind: core.kind, itemId: core.itemId, body: core.body, verdict: core.verdict)
    }
}

/// The unsent writes a store holds, with the confirmation ``WorkingCopy/remove(store:confirming:)`` takes to lose
/// exactly these.
public struct UnsentWrites: Sendable, Hashable {
    /// In queue order.
    public let writes: [UnsentWrite]
    /// Stands for every field of every write in `writes`, in that order.
    public let confirmation: String

    init(_ core: MarfaCore.UnsentWrites) {
        writes = core.writes.map(UnsentWrite.init)
        confirmation = core.confirmation
    }
}

/// What ``WorkingCopy/setAsideDamaged(store:)`` did.
public struct SetAside: Sendable, Hashable {
    /// Where the damaged store now is, with its logs beside it.
    public var setAside: String
    /// The writes the new store holds.
    public var carried: UInt64
    /// The writes in the old queue that could not be read.
    public var unread: UInt64
    /// The id of each unread write whose id could be read.
    public var unreadIds: [String]
    /// Whether the old queue was read whole, every write found and every record that decides how a write is sent.
    ///
    /// Where not, the set-aside store may hold more, and every file the cache held stays until that store is removed
    /// or moved from where the set-aside put it.
    public var whole: Bool
    /// The carried writes held blocked ``BlockedReason/recordUnread``.
    public var recordUnread: UInt64

    public init(
        setAside: String, carried: UInt64, unread: UInt64, unreadIds: [String], whole: Bool, recordUnread: UInt64
    ) {
        self.setAside = setAside
        self.carried = carried
        self.unread = unread
        self.unreadIds = unreadIds
        self.whole = whole
        self.recordUnread = recordUnread
    }

    init(_ core: MarfaCore.SetAside) {
        self.init(
            setAside: core.setAside, carried: core.carried, unread: core.unread, unreadIds: core.unreadIds,
            whole: core.whole, recordUnread: core.recordUnread)
    }
}

/// Reads, sets aside or removes a store that ``WorkingCopy/open(store:server:fileBudget:ifRefused:)`` refuses.
///
/// Close every copy of the store in this process before any call here.
extension WorkingCopy {
    /// Reads every page of the store and checks each index against its rows, changing nothing.
    ///
    /// Throws ``MarfaError/storeDamaged(path:reason:unsent:setAsideStopped:message:)`` where SQLite cannot read it,
    /// ``MarfaError/wrongSchema(path:reason:unsent:message:)`` where another build made it, and
    /// ``MarfaError/readingHandle(message:)`` while another process writes it. A damaged store met part way through
    /// another call is refused with an empty path; this names it. It reads the whole file.
    public static func check(store: URL) async throws {
        let path = store.path
        try await background { try checkStore(path: path) }
    }

    /// The unsent writes the store holds, whether it is damaged, made by another build, or whole.
    ///
    /// A path with no store lists no writes. Throws `readingHandle` while another process or open copy writes the
    /// store.
    public static func unsentWrites(in store: URL) async throws -> UnsentWrites {
        let path = store.path
        return try await background { UnsentWrites(try readUnsent(path: path)) }
    }

    /// Moves the damaged store and its logs to `<store>.damaged-<n>`, never deleting them, and makes a new store
    /// at `store` that carries every write the damaged queue lets be read.
    ///
    /// The new store holds no copy: hydrate it, then drain, to send what it carries. A carried write keeps the
    /// instance it was made for, as any queued write does. Throws `invalid` for a store that opens as it is or a
    /// folder's store, ``MarfaError/wrongSchema(path:reason:unsent:message:)`` for a store another build made, and
    /// `readingHandle` while another process writes it. A set-aside that stopped part way is finished by calling
    /// again.
    public static func setAsideDamaged(store: URL) async throws -> SetAside {
        let path = store.path
        return try await background { SetAside(try MarfaCore.setAsideDamaged(path: path)) }
    }

    /// Removes the store only when its queue is unreadable or empty.
    ///
    /// Where the whole list of unsent writes reads and holds any write, it leaves the store and throws
    /// ``MarfaError/unsentDiffers(path:unsent:message:)`` with the number it would have lost; show
    /// ``unsentWrites(in:)`` and, if the person agrees, call ``remove(store:confirming:)``. Throws `storeDamaged`
    /// with `setAsideStopped` true while a set-aside is unfinished, and otherwise as `remove` does.
    public static func removeLosingAll(store: URL) async throws {
        let path = store.path
        try await background { try removeStoreLosingAll(path: path) }
    }
}
