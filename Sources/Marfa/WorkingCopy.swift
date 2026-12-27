import Foundation
package import MarfaCore
import Synchronization

/// A local copy of a slice of one server, and the queue of writes it holds for that server.
///
/// The app decides when to hydrate, catch up and drain. Calls that can wait on the store or the network run off the
/// caller's thread.
public final class WorkingCopy: Sendable {
    let holder: CoreHolder
    let feed: Feed
    let lifecycle: Lifecycle

    public let items: Items
    public let edges: Edges
    public let tags: Tags
    public let metadata: Metadata
    public let extensions: Extensions
    public let tables: Tables
    public let blobs: Blobs
    public let queue: Queue
    public let catalog: Catalog

    init(
        holder: CoreHolder, hasServer: Bool, refillPace: Feed.RefillPace = .standard,
        syncPace: Lifecycle.Pace = .standard, refillClock: Feed.RefillClock = .continuous
    ) {
        self.holder = holder
        feed = Feed(
            holder: holder, watched: hasServer || holder.handle == .reader, refillPace: refillPace,
            clock: refillClock)
        lifecycle = Lifecycle(holder: holder, feed: feed, hasServer: hasServer, pace: syncPace, clock: refillClock)
        items = Items(holder: holder, feed: feed)
        edges = Edges(holder: holder, feed: feed)
        tags = Tags(holder: holder, feed: feed)
        metadata = Metadata(holder: holder, feed: feed)
        extensions = Extensions(holder: holder, feed: feed)
        tables = Tables(holder: holder, feed: feed)
        blobs = Blobs(holder: holder, feed: feed)
        queue = Queue(holder: holder, feed: feed, lifecycle: lifecycle)
        catalog = Catalog(holder: holder)
    }

    package convenience init(core: any CoreProtocol) {
        self.init(holder: CoreHolder(core, stops: false), hasServer: false)
    }

    package func announce(_ change: Change) {
        feed.announce(change)
    }

    #if DEBUG
    package func script(_ update: CopyUpdate) {
        lifecycle.script(update)
    }
    #endif

    /// What ``open(store:server:fileBudget:ifRefused:)`` does with a store another build of the core made.
    public enum IfRefused: Sendable, Hashable {
        /// Throws `wrongSchema` and leaves the store as it is.
        case keep
        /// Replaces the store with an empty one when no write is unsent, and throws `wrongSchema` with that count otherwise.
        case replace
    }

    /// Opens the store at `store`, making it when absent.
    ///
    /// A store whose hydration was interrupted or whose reach expired needs a completed hydration first. A second opener
    /// of one store gets a reading handle.
    ///
    /// Throws:
    /// - `MarfaError.store` when the lock file cannot be opened for writing, and when the budget cannot be set after a
    ///   refused store was replaced: the copy is closed and the new store is in place.
    /// - `SignInError.notSignedIn` for a credential whose sign-in the keychain no longer holds.
    /// - `MarfaError.storeDamaged` for a store SQLite cannot read: recover it with ``setAsideDamaged(store:)`` or
    ///   ``removeLosingAll(store:)``.
    /// - `MarfaError.wrongSchema` for a store another build made, whose `unsent` counts the writes the server has not
    ///   taken: show the person ``unsentWrites(in:)`` and call ``remove(store:confirming:)`` to give them up.
    /// - `readingHandle` for `.replace` while another process writes the store, and for a `fileBudget` on a reader.
    ///
    /// A replacement loses the pins, the position in the server's events and the declared types: hydrate the new copy.
    /// A store made against a server at another address keeps its writes, and the first call that asks the server throws
    /// `wrongServer` unless the same instance answers.
    public static func open(
        store: URL, server: Server? = nil, fileBudget: FileBudget? = nil, ifRefused: IfRefused = .keep
    ) async throws -> WorkingCopy {
        let path = store.path
        let url = server?.url.absoluteString
        let credential = server?.credential
        let (core, replaced) = try await background { () throws -> (Core, Bool) in
            let renewer = credential.map(TokenRenewer.init)
            let key = try server?.openingToken()
            do {
                return (try Core.open(path: path, url: url, key: key, renewer: renewer), false)
            } catch MarfaCore.MarfaError.WrongSchema(_, _, unsent: 0, _) where ifRefused == .replace {
                do {
                    return (try Core.replaceRefused(path: path, url: url, key: key, renewer: renewer), true)
                } catch let refusal as MarfaCore.MarfaError where refusal.isLostReplacementRace {
                    // Opening never deletes, so the second opener gets a reading handle or the copy as it is.
                    do {
                        return (try Core.open(path: path, url: url, key: key, renewer: renewer), false)
                    } catch {
                        throw refusal
                    }
                }
            }
        }
        let copy: WorkingCopy
        if let url {
            let reopen: @Sendable (CoreHolder.Opening) throws -> any CoreProtocol = { opening in
                try Core.open(path: path, url: url, key: opening.key, renewer: opening.renewer)
            }
            copy = WorkingCopy(holder: CoreHolder(core, reopen: reopen, address: url), hasServer: true)
        } else {
            copy = WorkingCopy(holder: CoreHolder(core), hasServer: false)
        }
        try await copy.applyingOpeningBudget(fileBudget, replaced: replaced)
        return copy
    }

    /// Removes the store at `store`, its log, the files it fetched and its writer lock, and nothing else beside it.
    ///
    /// Close every copy of the store in this process first. `unsent` is what ``unsentWrites(in:)`` answered: the removal
    /// reads them again under the writer lock and removes nothing unless they are exactly those, throwing `unsentDiffers`
    /// with how many the store holds now: show the person the new writes and ask again.
    ///
    /// Throws `readingHandle` while another process, or another open copy in this one, writes the store, and `invalid`
    /// for a folder's store.
    public static func remove(store: URL, confirming unsent: UnsentWrites) async throws {
        let path = store.path
        let confirmation = unsent.confirmation
        try await background { try removeStore(path: path, confirmation: confirmation) }
    }

    func applyingOpeningBudget(_ fileBudget: FileBudget?, replaced: Bool) async throws {
        guard let fileBudget else { return }
        do {
            _ = try await blobs.setBudget(fileBudget)
        } catch {
            await close()
            guard replaced else { throw error }
            throw MarfaError.store(
                message: "The refused store was replaced, but its file budget could not be set "
                    + "(\(error.localizedDescription)). Open the store again and set the budget with Blobs.setBudget(_:)."
            )
        }
    }

    /// Opens a store another process writes, to read it only, and refuses a path where no store has been made.
    public static func openReader(store: URL) async throws -> WorkingCopy {
        let core = try await background { try Core.openReader(path: store.path) }
        return WorkingCopy(holder: CoreHolder(core), hasServer: false)
    }

    /// The role the copy holds, which is the last one it held once closed.
    public var handle: Handle { holder.handle }

    public func status() async throws -> Status {
        try await holder.run { core in Status(try core.status()) }
    }

    /// Replaces the copy with every item of `types` at `tier`, with their tags and the edges going out from them.
    ///
    /// `tier` is one tier or `.all`. `edgeTypes` also holds each named edge type whole. `["*"]` alone is every type but
    /// the hidden ones, `system.*` and `app.*`; beside hidden types it adds them, and beside a visible type it throws
    /// `invalid`.
    ///
    /// Until a fill completes, reads answer the rows that have arrived, marked `.partial` (`.stale` for a stale copy), a
    /// read of a view throws `hydrationIncomplete`, item writes are queued and edge writes throw `hydrationIncomplete`.
    /// One hydration runs at a time: a call made meanwhile, or a `catchUp()`, waits for it.
    ///
    /// With `inPlaceOnly` the call removes nothing and throws before changing anything where it would not be a refill:
    /// - `instanceChanged` for a copy built from another instance;
    /// - `copyExpired` with the reason `not_stale`, `reach_changed`, `slice_changed` or `head_past_log`.
    ///
    /// A server that refuses the credential or the reach of a stale copy ends it: `status().hydration` is `.stale` for a
    /// copy kept and `.expired` for a copy ended.
    public func hydrate(types: [String], tier: SliceTier, edgeTypes: [String] = [], inPlaceOnly: Bool = false)
        async throws -> HydrateReport
    {
        try await fill(.hydration(types: types, tier: tier.core, edgeTypes: edgeTypes), inPlaceOnly: inPlaceOnly)
    }

    /// Reads every item of the slice the copy holds from the server again, without emptying the copy first.
    ///
    /// Every queued write, waiting upload, kept attachment and pin stays. Where a ``CopyDriver`` keeps the copy, call
    /// ``CopyDriver/downloadAgain()`` instead.
    ///
    /// It asks the server before it changes anything, so a server that can't be reached, or refuses the key, leaves a
    /// whole copy whole. Once the download has begun, `status().hydration` is `.stale` until a fill completes:
    /// - A list, a search and a read by ID answer from the items held, marked `.stale`, and an item write is queued.
    /// - A read of a view's items, a read or write of an edge, and ``changes(since:most:)`` throw `hydrationIncomplete`.
    ///
    /// Canceling the task stops it and throws `canceled`. After that, or a lost connection, call it again or hydrate the
    /// same slice: either carries on in place. A call made while another runs waits for it and answers its report.
    ///
    /// Throws an error with ``MarfaError/isHydrationNeeded``, having removed nothing, where only a hydration will do:
    /// - `instanceChanged`, or `copyExpired` with the reason `reach_changed` or `head_past_log`: the copy would have to be
    ///   emptied first, so ask the person, then hydrate. `status().hydration` is `.expired` where the refusal ended the
    ///   copy.
    /// - `noCursor`, `hydrationIncomplete` or `copyExpired` for a copy that was not whole, asking the server nothing.
    public func downloadAgain() async throws -> HydrateReport {
        try await fill(.again, inPlaceOnly: true)
    }

    private func fill(_ filling: Feed.Filling, inPlaceOnly: Bool) async throws -> HydrateReport {
        let (began, key) = (lifecycle.streamsLetGo(), lifecycle.keyEpoch)
        let report = try await feed.fill(filling, inPlaceOnly: inPlaceOnly) { [lifecycle] outcome in
            switch outcome {
            case .success:
                lifecycle.pulled(keyEpoch: key, began: began)
            case .failure(let error):
                // A fill only in place that is refused for the copy it found leaves that copy to its follow, which says
                // whether it needs a hydration, so only a refused key or a failure that may mend is told here.
                if let refusal = error as? MarfaError, inPlaceOnly, !refusal.isKeyRefusal, !refusal.isTransient {
                    return
                }
                lifecycle.failed(error, keyEpoch: key)
            }
        }
        return HydrateReport(report)
    }

    /// Replaces the app's declared types, each a type definition.
    ///
    /// A type outside `app.` is refused `invalid`. Offline creates are checked against the declarations.
    public func declareTypes(_ types: [JSONObject]) async throws {
        try await holder.run { core in try core.declareTypes(types: types.map(\.core)) }
        feed.announce(Change(origin: .refreshed(.catalog), itemId: nil, edgeId: nil))
    }

    public func declaredTypes() async throws -> [JSONObject] {
        try await holder.run { core in try core.declaredTypes().map(JSONObject.init) }
    }

    /// Reads and holds an item whatever the slice says of it.
    ///
    /// Throws `notFound` with the code `trashed` for an item in the bin, so the app can offer to restore it, and with
    /// `not_found` for one the server does not hold.
    public func pin(_ id: String) async throws -> PinReport {
        let report = PinReport(try await holder.runBlocking { core in try core.pin(id: id) })
        feed.announce(Change(origin: .refreshed(.pinned), itemId: id, edgeId: nil))
        return report
    }

    /// Lets an item outside the slice go unless queued writes still need it.
    public func unpin(_ id: String) async throws -> PinReport {
        let report = PinReport(try await holder.run { core in try core.unpin(id: id) })
        feed.announce(Change(origin: .refreshed(.unpinned), itemId: id, edgeId: nil))
        return report
    }

    /// Reads the type catalog again, then applies every event since the last hydration or catch-up.
    ///
    /// A held table it could not fill does not fail the call: ``CatchUpReport/tables`` names the failure. A call made
    /// while a hydration runs waits for it.
    public func catchUp() async throws -> CatchUpReport {
        let (began, key) = (lifecycle.streamsLetGo(), lifecycle.keyEpoch)
        return try await caughtUp(holder, feed) { [lifecycle] outcome in
            switch outcome {
            case .success: lifecycle.pulled(keyEpoch: key, began: began)
            case .failure(let error): lifecycle.failed(error, keyEpoch: key)
            }
        }
    }

    /// Full-text search over indexed fields and tags, best match first.
    ///
    /// A hidden `app.*` or `system.*` item is left out as ``Items/list(_:sort:)`` says.
    public func search(_ query: String, filters: SearchFilters = SearchFilters(), limit: Int = 20) async throws
        -> Rows<SearchHit>
    {
        try await holder.run { core in
            try core.search(query: query, filters: filters.core, limit: UInt32(clamping: limit)).answer
        }
    }

    /// What changes in the copy while the stream is held, to read again by.
    ///
    /// Each change arrives as it happens, uncoalesced, and a stream that stops stays stopped; ``updates()`` coalesces
    /// the changes and keeps the follow going. Rows whose ``Item/readOnly`` moved arrive as `.server` with the event
    /// `item.updated` and no `itemId`: read the copy again.
    ///
    /// A writer with a server follows the server's events only while a stream is held. On a store with no completed
    /// hydration the follow waits, asking the server nothing, until one completes. It drains the queue when the server
    /// comes back or after a drain left a write undelivered; a copy without a server, and a reader, drain nothing.
    ///
    /// When the server's event log has let the copy's cursor go, `status().hydration` is `.stale` and the copy fills
    /// itself again over its slice, telling the streams `.refreshed(.hydrated)`; a copy the app is hydrating, or has made
    /// whole, is left to that hydration.
    ///
    /// Every stream is told `.stopped` when:
    /// - the follow stops with any other error, or the server refuses the refill;
    /// - the core refuses to fill in place (`instanceChanged`, or `copyExpired` with the reason `reach_changed`,
    ///   `slice_changed`, `head_past_log` or `not_stale`);
    /// - the copy was already stale as the follow began (`copyExpired` with `catchup_too_old`), such as after
    ///   ``use(_:)``.
    ///
    /// A stopped stream stays stopped until the app's next hydration or catch-up, or until a stream is asked for while
    /// none is held; hydrate the same slice to fill a `.stale` copy again. A stream the core's own fault ended finishes
    /// after `.stopped`: ask for a new one.
    public func changes() -> AsyncStream<Change> {
        let (stream, continuation) = AsyncStream<Change>.makeStream()
        // Set before the stream is added: one finished in between would keep
        // a handler set after, and with it the feed and the core.
        let token = UUID()
        continuation.onTermination = { [feed] _ in feed.remove(token) }
        _ = feed.add(continuation, as: token)
        return stream
    }

    /// What to read again as the copy changes, and what the copy is doing with its server, for as long as the sequence is
    /// held.
    ///
    /// The first update asks to read everything and says the copy's ``CopyConnection``. Each later one names what changed,
    /// or is ``Reread/everything`` when more than 1,000 items, edges or tables changed. Iterate the sequence once.
    ///
    /// A run of changes is told as one update: after an update, the next one comes no sooner than 100 milliseconds
    /// later and names every change made meanwhile. A change after a quiet spell is told at once.
    ///
    /// While any sequence is held, a writer with a server follows the server's events, as a held ``changes()`` stream
    /// makes it, and retries a failed catch-up or an undelivered drain on its own; a ``CopyDriver`` drains after
    /// the writes made through it, and without one the app drains after its own writes.
    ///
    /// The first sequence says `.following` only once the server has answered. Releasing every sequence stops the
    /// follow and every retry. ``close()`` ends each sequence with an update whose connection is `.closed`.
    public func updates() -> CopyUpdates {
        lifecycle.updates()
    }

    /// Ends every ``changes()`` stream and ``updates()`` sequence, stops what feeds them, and releases the store, so
    /// another opener can take the writer role once this returns.
    ///
    /// Calls already running finish first. Every call made after it begins, on the copy or any of its parts, throws
    /// `MarfaError.closed`. A second `close()` made while the first runs returns once the store is released.
    public func close() async {
        holder.refuseNewCalls()
        lifecycle.close()
        await feed.close()
        await holder.close()
    }

    /// Gives the copy a new sign-in or key for its server: the store is reopened with the token of `server`, and the
    /// copy goes on with it.
    ///
    /// After `signedOut` or `.keyRefused`, call this even if the credential is unchanged. If the new sign-in changes the
    /// copy's reach, `updates()` reports `.needsHydration`.
    ///
    /// Until the new token is in use every call on the copy throws `keyChanging`: ask again. `handle` is taken again, so
    /// it is a reader if another opener took the writer role in between.
    ///
    /// Throws `noServer` for a copy opened without a server, `wrongServer` for a server at another address,
    /// `SignInError.notSignedIn` for a credential whose sign-in the keychain no longer holds, and `closed` for a closed
    /// copy. In each of these but the last, nothing changes; when the store cannot be opened again the copy is closed.
    public func use(_ server: Server) async throws {
        try holder.beginKeyChange(to: server.url)
        let opening: CoreHolder.Opening
        do {
            opening = CoreHolder.Opening(
                key: try server.openingToken(), renewer: server.credential.map(TokenRenewer.init))
        } catch {
            holder.endKeyChange()
            feed.rejoin(readsOnly: holder.handle == .reader)
            throw error
        }
        lifecycle.keyWillChange()
        do {
            try await feed.suspend()
        } catch {
            holder.endKeyChange()
            feed.rejoin(readsOnly: holder.handle == .reader)
            lifecycle.keyChanged(replaced: false)
            throw error
        }
        do {
            try await holder.replace(opening)
        } catch {
            holder.endKeyChange()
            if holder.isClosed {
                lifecycle.close()
                await feed.close()
            }
            feed.resume(readsOnly: false)
            lifecycle.keyChanged(replaced: false)
            throw error
        }
        lifecycle.keyReplaced()
        // The feed takes its places in the new core through the holder, which refuses calls until the key change ends.
        holder.endKeyChange()
        feed.resume(readsOnly: holder.handle == .reader)
        lifecycle.keyChanged(replaced: true)
    }
}

extension DrainReport {
    func changes() -> [Change] {
        var told = verdicts.filter { $0.verdict != nil }.map {
            Change(origin: .answered($0), itemId: $0.itemId, edgeId: $0.edgeId)
        }
        if !verdicts.isEmpty { told.append(Change(origin: .refreshed(.drained), itemId: nil, edgeId: nil)) }
        return told
    }
}

/// One change to the copy, and where it came from.
public struct Change: Sendable, Hashable {
    public enum Origin: Sendable, Hashable {
        case local(WriteKind)
        case server(event: String, cursor: String)
        /// The follow cannot have its stream, for this failure.
        case serverUnreachable(MarfaError)
        /// A request reached the server after `.serverUnreachable`.
        case serverReachable
        /// The follow's drain ended, told after the `.answered` and `.refreshed(.drained)` of the writes it answered.
        case queueDrained(DrainReport)
        /// The follow's drain stopped with this error; the writes it did not reach stay queued.
        case queueNotDrained(MarfaError)
        /// A drain answered this write; `itemId` and `edgeId` name what it wrote.
        case answered(DrainVerdict)
        /// The writer saved; a reader should read again.
        case saved(dataVersion: Int64)
        /// Many rows may have changed at once.
        case refreshed(Refresh)
        /// What fed the stream stopped with this error. Local writes are still told.
        case stopped(MarfaError)
    }

    public enum Refresh: Sendable, Hashable {
        /// Everything may have changed, the type catalog included.
        case hydrated
        /// A hydration failed or was canceled part way. The rows it wrote stay, so a reader should read again.
        case unfinished
        case caughtUp
        case drained
        case withdrawn
        /// Answered or refused writes left the queue; read the queue again.
        case forgotten
        case pinned
        case unpinned
        /// An item, named by `itemId`, was purged and left the copy.
        case purged
        /// Items were moved to the bin; read the copy's rows again.
        case trashed
        /// A folder's settings, named by `itemId`, were created, changed or revoked.
        case folderWritten
        /// A view, named by `itemId`, was created or changed. A deleted view is told as `.purged`.
        case viewWritten
        /// The app replaced its declarations, or a refresh read a changed type catalog; read `catalog` again.
        case catalog
        /// The copy's held tables or their rows changed. ``Change/itemId`` names the item a follow filled a table for.
        case tables
    }

    public let origin: Origin
    public let itemId: String?
    public let edgeId: String?

    public init(origin: Origin, itemId: String?, edgeId: String?) {
        self.origin = origin
        self.itemId = itemId
        self.edgeId = edgeId
    }
}

public struct Items: Sendable {
    let holder: CoreHolder
    let feed: Feed

    /// The items `filters` select.
    ///
    /// An `app.*` or `system.*` item is hidden: a list leaves it out unless `filters.types` names its type, or a hidden
    /// type above it, exactly; a wildcard such as `app.acme.*` opens none. A list of the bin's state alone shows hidden
    /// items.
    public func list(_ filters: ListFilters = ListFilters(), sort: Sort? = nil) async throws -> Rows<Item> {
        try await holder.run { core in try core.list(filters: filters.core, sort: sort?.core).answer }
    }

    /// `nil` for an item in the bin or not held.
    ///
    /// While a hydration fills the copy, asking for an item not held yet throws `hydrationIncomplete`.
    public func get(_ id: String) async throws -> Item? {
        try await holder.run { core in try core.get(id: id).map(Item.init) }
    }

    /// The ID of the item a conflicted copy was made from, the item its `derived-from` edge points to.
    ///
    /// `nil` unless `id` is a held item outside the bin, tagged `conflicted-copy` and linked. The original may not be held.
    public func original(ofConflictedCopy id: String) async throws -> String? {
        try await holder.run { core in try core.originalOfConflictedCopy(id: id) }
    }

    /// The held conflicted copies made from an item, oldest link first, those in the bin left out; the item need not be held.
    public func conflictedCopies(of id: String) async throws -> [Item] {
        try await holder.run { core in try core.conflictedCopiesOf(id: id).map(Item.init) }
    }

    /// Read from the held row, with no request.
    public func thumbnail(_ id: String) async throws -> Thumbnail? {
        try await holder.run { core in try core.thumbnail(id: id).map(Thumbnail.init) }
    }

    public func create(_ draft: Draft) async throws -> QueuedWrite {
        try await write { core in try core.createItem(draft: draft.core) }
    }

    /// Refused unless `edit.baseVersion` is the version the copy holds, one below 0 included.
    ///
    /// An ``Item/version`` below 0 stands until the conflicted copy is made or the server's item moves. An edit that
    /// names it after that throws ``MarfaError/invalid(message:)``, or `versionConflict` where `edit.exact` is set: read
    /// the item again.
    public func update(_ id: String, _ edit: Edit) async throws -> QueuedWrite {
        try await write { core in try core.updateItem(id: id, edit: edit.core) }
    }

    /// Queues an edit based on an older version; the server merges it against what was read, unless `edit.exact` is set.
    ///
    /// An edit that names an ``Item/version`` below 0 the copy has stopped showing is kept as a conflicted copy of its own,
    /// unless the server's item already holds what it sends. So is one that names 0, once this working copy has made a
    /// conflicted copy of another edit of the item. With `edit.exact` set, neither is kept: one that names such a version
    /// below 0 throws `versionConflict`.
    public func updateAsRead(_ id: String, _ edit: Edit) async throws -> QueuedWrite {
        try await write { core in try core.updateItemAsRead(id: id, edit: edit.core) }
    }

    /// Moves an item to the bin, and queues the delete.
    public func delete(_ id: String) async throws -> QueuedWrite {
        try await write { core in try core.deleteItem(id: id) }
    }

    /// Moves one item to the bin, and queues the delete; its cascade children and parts stay where they are.
    ///
    /// The write carries the version the copy holds and is sent as `POST /items/trash-named`. An item the copy holds in
    /// the bin throws `MarfaError.notFound` with the code `item_not_found`, and nothing is queued.
    ///
    /// A refusal from the server arrives as the write's verdict when the queue drains. A `block` edge gives a refusal with
    /// `edge_constraint_violation`, and a version the server has moved past leaves the write `blocked` until the conflict
    /// is resolved.
    public func trashNamed(_ id: String) async throws -> QueuedWrite {
        try await write { core in try core.trashNamedItem(id: id) }
    }

    /// Destroys an item in the bin on the server now, and takes it, its edges and its pin out of the copy once the
    /// server accepts it.
    ///
    /// Never queued: the key needs `items.purge` and write on the item's type. It is sent at `version`, the version the
    /// person was shown, else the version the copy holds, so an item changed elsewhere since throws `versionConflict`.
    ///
    /// Before anything is sent, it throws:
    /// - `notFound` with the code `not_held` for an item the copy does not hold, with no `version`;
    /// - `validation` with the code `invalid_transition` for one the copy shows outside the bin;
    /// - `invalid` for one with a write still waiting.
    ///
    /// Offline it throws `network`, and a copy with no server throws `noServer`. A `network` failure after the request
    /// went out may follow a purge the server made.
    public func purge(_ id: String, version: Int64? = nil) async throws {
        try await holder.runBlocking { core in try core.purgeItem(id: id, version: version) }
        feed.announce(Change(origin: .refreshed(.purged), itemId: id, edgeId: nil))
    }

    /// One page of the server's bin, newest change first, whatever the copy's slice: read online and held nowhere in
    /// the copy.
    ///
    /// Each item's `updatedAt` stands for when it went to the bin. `limit` is held to 1 through 100, and a page may come
    /// back short, or empty, with a `nextCursor` still to follow; pass it as `after`. Offline it throws `network`, and a
    /// copy with no server throws `noServer`.
    public func bin(type: String? = nil, after cursor: String? = nil, limit: Int = 50) async throws -> BinPage {
        try await holder.runBlocking { core in
            BinPage(try core.bin(type: type, cursor: cursor, limit: UInt32(clamping: limit)))
        }
    }

    /// Takes an item out of the bin, and queues the restore.
    ///
    /// An item the copy does not hold, such as one read from ``bin(type:after:limit:)``, is restored by id: shown
    /// nowhere until the server answers.
    public func restore(_ id: String) async throws -> QueuedWrite {
        try await write { core in try core.restoreItem(id: id) }
    }

    /// Queues a move from the state the copy shows.
    ///
    /// Pass the state the person saw as `from` to refuse a stale move: a mismatch throws `MarfaError.validation` with code
    /// `state_conflict`. If the item moves on the server first, the write's refused verdict carries the server's code.
    ///
    /// A move the server's graph does not hold, such as from the bin to archived or to the state the item is in, throws
    /// `MarfaError.validation` with the code `invalid_transition`, and nothing is queued.
    public func transition(_ id: String, to state: ItemState, from: ItemState? = nil) async throws -> QueuedWrite {
        try await write { core in try core.transitionItem(id: id, state: state.core, from: from?.core) }
    }

    /// Queues three writes, each with its own verdict: the upload, a file item
    /// naming the bytes, and an `attached-to` edge from the file to the item.
    public func attach(to id: String, file: URL, _ attachment: Attachment = Attachment()) async throws -> Attached {
        let attached = try await holder.run { core in
            Attached(try core.attach(id: id, path: file.path, attachment: attachment.core))
        }
        for write in [attached.upload, attached.item, attached.edge] {
            feed.announce(write)
        }
        return attached
    }

    /// Attaches `file` to the item and adds its embed to the end of the item's body, after a blank line.
    ///
    /// Queues the writes of ``attach(to:file:_:)`` and an edit of the body, based on the body and version the copy holds,
    /// so a body another device changes first is answered as the type's merge policy says.
    /// - Where the file's title cannot name it alone in an embed, the body is left as it was.
    /// - An edit of the same body queued while this one runs is replaced, not merged: make an item's body edits one after
    ///   another.
    ///
    /// Throws `EmbedFailure`, with the attachment, where the file was attached and the body step failed; any other error
    /// means nothing was written.
    public func embed(file: URL, in id: String, _ attachment: Attachment = Attachment()) async throws -> Embedded {
        let (attached, body) = try await holder.run { core -> (Attached, Result<(QueuedWrite, String), any Error>) in
            let attached = Attached(try core.attach(id: id, path: file.path, attachment: attachment.core))
            return (attached, Result { try translated { try Self.writeEmbed(attached, into: id, core) } })
        }
        for write in [attached.upload, attached.item, attached.edge] {
            feed.announce(write)
        }
        let written: QueuedWrite
        let embed: String
        do {
            (written, embed) = try body.get()
        } catch {
            throw EmbedFailure(attached: attached, cause: error)
        }
        feed.announce(written)
        return Embedded(attached: attached, body: written, embed: embed)
    }

    private static func writeEmbed(_ attached: Attached, into id: String, _ core: any CoreProtocol) throws -> (
        QueuedWrite, String
    ) {
        let embed = try core.embedText(id: id, file: attached.item.itemId ?? "")
        guard let host = try core.get(id: id).map(Item.init) else {
            throw MarfaError.notFound(
                code: "item_not_found", message: "\(id) is not a row this copy holds",
                server: nil)
        }
        let field = try core.itemType(id: host.type).bodyField ?? "body"
        let body = host.properties[field]?.string ?? ""
        let separator = String(
            repeating: "\n", count: body.isEmpty ? 0 : max(0, 2 - body.reversed().prefix(while: \.isNewline).count))
        let edit = Edit(properties: [field: .string(body + separator + embed)], baseVersion: host.version)
        return (QueuedWrite(try core.updateItem(id: id, edit: edit.core)), embed)
    }

    /// Each link and each embed of a file in the item's body, in body order, read from the copy alone.
    ///
    /// Each names the item it resolves to, or says why it names none: `pending` until the server's lookup has answered,
    /// `missing`, `ambiguous` or `refused`. Throws `notFound` for an item the copy does not hold.
    public func links(in id: String) async throws -> BodyLinks {
        try await holder.run { core in BodyLinks(try core.bodyLinks(id: id)) }
    }

    /// The text that embeds `file`, an attachment of the item `id`, in that item's body: `![[title]]`.
    ///
    /// Throws `notFound` where the copy does not hold the item or the file, and `invalid` where `file` is not a file
    /// item attached to the item, or has a title that cannot name it alone.
    public func embedText(of file: String, in id: String) async throws -> String {
        try await holder.run { core in try core.embedText(id: id, file: file) }
    }

    /// Adds `file` as an item of its own, attached to nothing, with a tag write for each of `tags`.
    ///
    /// Queues the upload of the bytes and a file item that names them, then one write per tag; `Added` holds the
    /// first two.
    public func addFile(_ file: URL, _ attachment: Attachment = Attachment(), tags: [String] = []) async throws
        -> Added
    {
        let added = try await holder.run { core in
            Added(try core.addFile(path: file.path, attachment: attachment.core, tags: tags))
        }
        for write in [added.upload, added.item] {
            feed.announce(write)
        }
        for _ in tags {
            feed.announce(Change(origin: .local(.addTag), itemId: added.item.itemId, edgeId: nil))
        }
        return added
    }

    private func write(_ work: @escaping @Sendable (any CoreProtocol) throws -> MarfaCore.QueuedWrite) async throws
        -> QueuedWrite
    {
        try await queued(holder, feed, work)
    }
}

public struct Edges: Sendable {
    let holder: CoreHolder
    let feed: Feed

    public func from(_ id: String) async throws -> [Edge] {
        try await holder.run { core in try core.edgesFrom(id: id).map(Edge.init) }
    }

    /// The edges the copy holds to one item, unsent ones included.
    ///
    /// An edge from an item outside the slice is held only when its type was hydrated whole or the copy pinned its
    /// source item.
    public func to(_ id: String) async throws -> [Edge] {
        try await holder.run { core in try core.edgesTo(id: id).map(Edge.init) }
    }

    /// One page of the edges the copy holds from one item whose type is one of `types`, unsent ones included, oldest
    /// created first.
    ///
    /// `limit` and ``EdgePage/total`` span all of `types` together, so a limit for each type is one call for each
    /// type. With no `limit` the page holds every edge, and `0` reads only the total. Pass a page's
    /// ``EdgePage/nextCursor`` as `after` to read the next. Throws `invalid` for no `types`, a negative `limit` or an
    /// `after` that is not a cursor.
    public func from(_ id: String, types: [String], limit: Int? = nil, after cursor: String? = nil) async throws
        -> EdgePage
    {
        let limit = try Self.pageSize(limit)
        return try await holder.run { core in
            EdgePage(try core.edgesFromOfTypes(id: id, types: types, limit: limit, after: cursor))
        }
    }

    /// One page of the edges the copy holds to one item whose type is one of `types`, as
    /// ``from(_:types:limit:after:)`` reads those from one.
    public func to(_ id: String, types: [String], limit: Int? = nil, after cursor: String? = nil) async throws
        -> EdgePage
    {
        let limit = try Self.pageSize(limit)
        return try await holder.run { core in
            EdgePage(try core.edgesToOfTypes(id: id, types: types, limit: limit, after: cursor))
        }
    }

    private static func pageSize(_ limit: Int?) throws -> UInt32? {
        guard let limit else { return nil }
        guard limit >= 0 else { throw MarfaError.invalid(message: "limit must not be negative") }
        return UInt32(clamping: limit)
    }

    /// Every edge of one type the copy holds, unsent ones included, oldest first.
    public func ofType(_ type: String) async throws -> [Edge] {
        try await holder.run { core in try core.edgesOfType(edgeType: type).map(Edge.init) }
    }

    /// Queues an edge.
    ///
    /// Refuses, before it queues anything, an edge the server would refuse for what the copy holds, as
    /// ``check(from:to:type:properties:id:)`` describes. Throws `hydrationIncomplete` until the copy is whole.
    public func create(
        from source: String, to target: String, type: String, properties: JSONObject = [:],
        id: String? = nil
    ) async throws -> QueuedWrite {
        let draft = Self.draft(from: source, to: target, type: type, properties: properties, id: id)
        return try await write { core in try core.createEdge(draft: draft) }
    }

    /// Throws what ``create(from:to:type:properties:id:)`` would throw for the same arguments now, and queues nothing.
    ///
    /// It judges the edge from the catalog, items and edges the copy holds, with no request, and refuses as the server
    /// does, in this order:
    /// - An edge from an item to itself throws `validation` with the code `edge_cycle`.
    /// - An end in the bin throws `notFound` with the code `item_not_found`.
    /// - An end of a type the edge type does not admit, nesting under a flat edge type, a duplicate edge, and an end that
    ///   already holds the one edge of the type it may throw `validation` with the code `edge_constraint_violation`, with
    ///   the `details` ``MarfaError/validation(code:message:details:server:)`` lists.
    /// - A cycle through edges the copy holds throws `edge_cycle`.
    ///
    /// Returning is not the server's verdict: where the copy does not hold what decides a refusal, such as an edge or a
    /// cycle outside its slice, the server judges the queued edge. Throws `hydrationIncomplete` until the copy is whole.
    public func check(
        from source: String, to target: String, type: String, properties: JSONObject = [:], id: String? = nil
    ) async throws {
        let draft = Self.draft(from: source, to: target, type: type, properties: properties, id: id)
        try await holder.run { core in try core.checkEdge(draft: draft) }
    }

    /// Throws what ``update(_:_:)`` would throw for a move of one end of the edge `id` now, and queues nothing.
    ///
    /// It refuses as ``EdgeEdit`` describes, and throws `notFound` with the code `edge_not_found` for an edge the copy
    /// does not hold. A move onto the end the edge already holds returns. Returning is not the server's verdict. Throws
    /// `hydrationIncomplete` until the copy is whole.
    public func check(_ id: String, moving move: EdgeEdit.Move) async throws {
        let moves = EdgeEdit.coreMove(move)
        try await holder.run { core in try core.checkEdgeMove(id: id, moves: moves) }
    }

    private static func draft(
        from source: String, to target: String, type: String, properties: JSONObject, id: String?
    ) -> MarfaCore.EdgeDraft {
        MarfaCore.EdgeDraft(
            fromId: source, toId: target, edgeType: type, properties: properties.core, id: id)
    }

    /// Changes an edge's properties, moves one of its ends, or both, in one queued write.
    ///
    /// Refused unless `edit.baseVersion` is the version the copy holds; ``check(_:moving:)`` answers a move's refusals
    /// first. A move to an item whose create is still queued waits for that create.
    public func update(_ id: String, _ edit: EdgeEdit) async throws -> QueuedWrite? {
        let written = try await holder.run { core in
            try core.updateEdge(id: id, edit: edit.core).map(QueuedWrite.init)
        }
        if let written { feed.announce(written) }
        return written
    }

    public func delete(_ id: String) async throws -> QueuedWrite {
        try await write { core in try core.deleteEdge(id: id) }
    }

    private func write(_ work: @escaping @Sendable (any CoreProtocol) throws -> MarfaCore.QueuedWrite) async throws
        -> QueuedWrite
    {
        try await queued(holder, feed, work)
    }
}

public struct Tags: Sendable {
    let holder: CoreHolder
    let feed: Feed

    /// Queues one write that adds one tag, leaving the item's other tags.
    ///
    /// One that would leave an item with more than 100 tags throws `validation_error`, and the tags added before it stay
    /// queued. To set every tag in one write, use ``Metadata/replaceTags(of:with:)``.
    public func add(_ tag: String, to id: String) async throws -> QueuedWrite {
        try await queued(holder, feed) { core in try core.addTag(id: id, tag: tag) }
    }

    public func remove(_ tag: String, from id: String) async throws -> QueuedWrite {
        try await queued(holder, feed) { core in try core.removeTag(id: id, tag: tag) }
    }
}

public struct Metadata: Sendable {
    let holder: CoreHolder
    let feed: Feed

    public func replaceTags(of id: String, with tags: [String]) async throws -> QueuedWrite {
        try await queued(holder, feed) { core in try core.replaceTags(id: id, tags: tags) }
    }
}

public struct Extensions: Sendable {
    let holder: CoreHolder
    let feed: Feed

    /// Queues one write that replaces the namespace's data whole.
    ///
    /// Pass `readRevision`, the `revision` a read of the namespace answered, including the one it answers for a namespace
    /// the item does not hold, to write only over what you read:
    /// - The server then refuses the write if the namespace changed since, and the drain blocks it `conflict_unresolved`
    ///   with your value kept in the queue.
    /// - With none, the write replaces the namespace as it stands. A released write is sent with none.
    ///
    /// Throws `MarfaError.invalid` for an empty `readRevision`.
    public func write(
        _ namespace: String, _ body: JSONObject, on id: String, readRevision: String? = nil
    ) async throws -> QueuedWrite {
        try await queued(holder, feed) { core in
            try core.writeExtension(id: id, namespace: namespace, body: body.core, readRevision: readRevision)
        }
    }

    /// Queues one write that removes the namespace, guarded by `readRevision` as ``write(_:_:on:readRevision:)`` is.
    public func delete(_ namespace: String, from id: String, readRevision: String? = nil) async throws
        -> QueuedWrite
    {
        try await queued(holder, feed) { core in
            try core.deleteExtension(id: id, namespace: namespace, readRevision: readRevision)
        }
    }
}

public struct Blobs: Sendable {
    let holder: CoreHolder
    let feed: Feed

    /// Copies the file's bytes beside the store and queues their upload.
    public func put(file: URL, mimeType: String? = nil) async throws -> QueuedWrite {
        try await queued(holder, feed) { core in
            try core.putBlob(path: file.path, mimeType: mimeType)
        }
    }

    /// Calls `body` with where a blob's bytes are held, fetching them first when they are not.
    ///
    /// The file stays in the cache until `body` returns or throws; copy it out if it must outlast the call. A reader, or
    /// a copy without a server, throws `bytesAbsent` instead of fetching.
    public func withFile<Result>(
        _ hash: String, isolation: isolated (any Actor)? = #isolation,
        _ body: (URL) async throws -> Result
    ) async throws -> Result {
        let lease = try await holder.runBlocking { core in try core.blob(hash: hash) }
        defer { withExtendedLifetime(lease) {} }
        return try await body(URL(fileURLWithPath: lease.path()))
    }

    public func isHeld(_ hash: String) async throws -> Bool {
        try await holder.run { core in try core.blobHeld(hash: hash) }
    }

    /// The cache of fetched files, as ``FileCache`` says.
    public func cache() async throws -> FileCache {
        try await holder.run { core in FileCache(try core.fileCache()) }
    }

    /// Chooses how the cache's budget is set, trims the cache to it at once, and returns the bytes the trim took.
    ///
    /// Files attached to items the copy holds stay outside the budget. Throws `readingHandle` for a reader.
    public func setBudget(_ budget: FileBudget) async throws -> UInt64 {
        try await holder.run { core in try core.setFileBudget(budget: budget.core) }
    }

    /// Trims the cache to its budget now, and returns the bytes it took.
    ///
    /// Throws `readingHandle` for a reader.
    public func trim() async throws -> UInt64 {
        try await holder.run { core in try core.trimFiles() }
    }

    /// Removes every file the cache holds that the device can fetch again, and leaves the file budget as it was.
    ///
    /// It keeps attachments, queued uploads, files being read inside ``withFile(_:isolation:_:)`` and partial files; an
    /// attachment made while the files go can lose its bytes, which the next ``fetchKept()`` brings back. Throws `store`
    /// where the cache cannot be read, and `readingHandle` for a reader.
    public func removeFetchedFiles() async throws -> UInt64 {
        try await holder.run { core in try core.removeFetchedFiles() }
    }

    /// Fetches the bytes of every file attached to an item the copy holds that the cache does not hold whole, so they are
    /// there offline.
    ///
    /// - It stops at the first file the disk has no room for, once the server cannot be reached, or once the server asks
    ///   for a longer wait; a file that fails otherwise is passed over. The report says what is still not held and why.
    /// - Canceling the task stops it and throws `canceled`; the files it had fetched stay.
    /// - Throws `readingHandle` for a reader and for a folder's copy, and `noServer` for a copy without a server.
    public func fetchKept() async throws -> KeptFetch {
        try await holder.runUntilCanceled { core, stop in KeptFetch(try core.fetchKept(stop: stop)) }
    }
}

public struct Queue: Sendable {
    let holder: CoreHolder
    let feed: Feed
    let lifecycle: Lifecycle

    public func all() async throws -> [QueuedWrite] {
        try await holder.run { core in try core.queue().map(QueuedWrite.init) }
    }

    /// The queued writes with these IDs, in the order of ``all()``, without reading the rest of the queue.
    ///
    /// An ID that names no write is left out.
    public func named(_ ids: [String]) async throws -> [QueuedWrite] {
        try await holder.run { core in try core.queueNamed(ids: ids).map(QueuedWrite.init) }
    }

    /// Sends what the queue holds once, and records each verdict.
    public func drain() async throws -> DrainReport {
        try await drainQueue(holder, feed, reporting: lifecycle)
    }

    /// Queues a blocked or dead write to go again on the next drain.
    ///
    /// The write keeps its idempotency key, unless it was blocked `keySpent`, `conflictUnresolved` or
    /// `ancestorUnavailable`, which go under a fresh one. A row write is released with every other write of its batch.
    public func release(_ id: String) async throws -> Bool {
        try await holder.run { core in try core.release(id: id) }
    }

    /// Releases the write only if it is still blocked for the given reason.
    ///
    /// Returns `false` if the write is missing or its verdict does not match; otherwise as ``release(_:)``.
    public func release(_ id: String, ifBlockedFor reason: BlockedReason) async throws -> Bool {
        try await holder.run { core in try core.releaseIfBlocked(id: id, reason: reason.core) }
    }

    public func release(reason: BlockedReason) async throws -> UInt64 {
        try await holder.run { core in try core.releaseReason(reason: reason.core) }
    }

    /// Takes a write that can never be sent out of the queue, and puts its row back to what the server holds.
    ///
    /// Only a dead write, or one blocked `keySpent`, `ancestorUnavailable`, `conflictUnresolved`, `failingAlone`,
    /// `instanceChanged`, `recordUnread` or `serverRestored`, is eligible; for any other verdict the result is empty.
    /// - Writes waiting on it through ``QueuedWrite/dependsOn`` are refused unsent, and one that only follows it in
    ///   ``QueuedWrite/follows`` keeps its place.
    /// - If the server already holds the item a withdrawn create made, its dependents lose that dependency and keep
    ///   their verdicts.
    ///
    /// Use ``discard(_:)`` once the person has recovered their content. The result lists every write withdrawn, a table
    /// batch's other writes included, and is empty if the copy changed while the affected rows were read: retry.
    public func withdraw(_ id: String) async throws -> [String] {
        let withdrawn = try await holder.run { core in try core.withdraw(id: id) }
        if !withdrawn.isEmpty {
            feed.announce(Change(origin: .refreshed(.withdrawn), itemId: nil, edgeId: nil))
        }
        return withdrawn
    }

    /// Clears answered writes, which otherwise stay in the queue with the server's answer.
    ///
    /// Blocked and dead writes stay until released or withdrawn, as does an answered write a waiting write depends on,
    /// and a refused write that carried content stays, its `body` readable, until ``discard(_:)``.
    public func forgetAnswered() async throws -> UInt64 {
        let forgotten = try await holder.run { core in try core.forgetAnswered() }
        announceForgotten(forgotten > 0)
        return forgotten
    }

    /// Clears only the named answered writes, under the rules ``forgetAnswered()`` keeps, and returns how many went.
    ///
    /// An id that names no write, or a write with no answer yet, is ignored.
    public func forgetAnswered(ids: [String]) async throws -> UInt64 {
        let forgotten = try await holder.run { core in try core.forgetAnsweredIds(ids: ids) }
        announceForgotten(forgotten > 0)
        return forgotten
    }

    /// Clears what ``forgetAnswered()`` clears and returns each write it took, as ``all()`` showed it, in one step.
    ///
    /// Two callers taking at once never both get one answer, and no answer is cleared without being returned.
    public func takeAnswered() async throws -> [QueuedWrite] {
        let taken = try await holder.run { core in try core.takeAnswered().map(QueuedWrite.init) }
        announceForgotten(!taken.isEmpty)
        return taken
    }

    /// Takes a refused write, and the content it carried, out of the queue.
    ///
    /// `false` for a write that is not refused or that a waiting write still depends on, and `notFound` for an id the
    /// queue does not hold.
    /// - A create refused onto a row its natural key names that no read has found is taken even with writes waiting on
    ///   it, and they are refused unsent.
    /// - A create's discard first waits for a drain already running to end.
    /// - A row write is taken with every other write of its batch.
    public func discard(_ id: String) async throws -> Bool {
        let discarded = try await holder.run { core in try core.discard(id: id) }
        announceForgotten(discarded)
        return discarded
    }

    private func announceForgotten(_ cleared: Bool) {
        guard cleared else { return }
        feed.announce(Change(origin: .refreshed(.forgotten), itemId: nil, edgeId: nil))
    }
}

func caughtUp(
    _ holder: CoreHolder, _ feed: Feed, told: ((Result<CatchUpReport, any Error>) -> Void)? = nil
) async throws -> CatchUpReport {
    // The core commits a new catalog before it applies anything, so a catch-up that then fails has still changed it.
    let (caughtUp, catalogChanged) = try await feed.catchUp {
        try await holder.runUntilCanceled { core, stop in
            do {
                let report = try core.catchUp(stop: stop)
                return (Result<CatchUpReport, MarfaError>.success(CatchUpReport(report)), report.catalogChanged)
            } catch MarfaCore.CatchUpError.Failed(let error, let catalogChanged) {
                return (.failure(MarfaError(error)), catalogChanged)
            }
        }
    } told: { outcome in
        switch outcome {
        case .success((let result, _)): told?(result.mapError { $0 as any Error })
        case .failure(let error): told?(.failure(error))
        }
    }
    if catalogChanged {
        feed.announce(Change(origin: .refreshed(.catalog), itemId: nil, edgeId: nil))
    }
    let report = try caughtUp.get()
    if report.applied > 0 || report.readOnlyHeld > 0 {
        feed.announce(Change(origin: .refreshed(.caughtUp), itemId: nil, edgeId: nil))
    }
    if !report.changedTables.isEmpty {
        feed.announce(Change(origin: .refreshed(.tables), itemId: nil, edgeId: nil))
    }
    return report
}

// The key is read once the core is leased, so a key change completing while the drain waits for room cannot give its
// result to the old key.
func drainQueue(_ holder: CoreHolder, _ feed: Feed, reporting lifecycle: Lifecycle, epoch: Int? = nil) async throws
    -> DrainReport
{
    let leased = Mutex<(keyEpoch: Int, pulls: Int)?>(nil)
    let outcome: Result<DrainReport, any Error>
    do {
        outcome = .success(
            DrainReport(
                try await holder.runUntilCanceled { core, stop in
                    leased.withLock { $0 = lifecycle.leased }
                    return try core.drain(stop: stop)
                }))
    } catch {
        outcome = .failure(error)
    }
    let (key, pulls) = leased.withLock { ($0?.keyEpoch, $0?.pulls) }
    switch outcome {
    case .success(let report):
        for change in report.changes() { feed.announce(change) }
        lifecycle.drained(report, epoch: epoch, keyEpoch: key)
        return report
    case .failure(let error):
        if key != nil || epoch != nil { lifecycle.drainFailed(error, epoch: epoch, keyEpoch: key, pulls: pulls) }
        throw error
    }
}

func queued(
    _ holder: CoreHolder, _ feed: Feed, _ work: @escaping @Sendable (any CoreProtocol) throws -> MarfaCore.QueuedWrite
)
    async throws -> QueuedWrite
{
    let written = try await holder.run { QueuedWrite(try work($0)) }
    feed.announce(written)
    return written
}

// Runs even for a canceled task, since releasing or opening the store must not be left half done.
func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await CoreQueue.blocking.run(cancelable: false, work)
}

func translated<T>(_ work: () throws -> T) throws -> T {
    do {
        return try work()
    } catch let error as MarfaCore.MarfaError {
        throw MarfaError(error)
    }
}

extension MarfaCore.MarfaError {
    fileprivate var isLostReplacementRace: Bool {
        switch self {
        case .ReadingHandle, .Invalid: true
        default: false
        }
    }
}
