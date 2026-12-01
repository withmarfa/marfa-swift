import Foundation
package import MarfaCore
import Synchronization

/// A local copy of a slice of one server, and the queue of writes it holds
/// for that server.
///
/// The app decides when to hydrate, catch up, drain and `forgetAnswered()`;
/// only a held `changes()` stream drains on its own, once when its server is
/// back and once after a drain left a write undelivered, and a held `updates()`
/// sequence also catches up and drains again to keep its follow going. Every call that can
/// wait on the store or the network runs off the caller's thread, and so does the place in the watch
/// that `changes()` and `updates()` take, which waits behind the copy's other calls on a reader.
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

    /// A copy over a core that is not the Rust one, for `MarfaTesting`.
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
        /// Replaces the store with an empty one of this build's shape when it holds no write the server has not
        /// taken, and throws `wrongSchema` with that count otherwise.
        case replace
    }

    /// Opens the store at `store`, making it when absent.
    ///
    /// A new store reads and queues writes before its first hydration. A store
    /// whose hydration was interrupted or whose reach expired requires a
    /// completed hydration before reads and writes resume.
    /// A server lets the copy hydrate, catch up and drain
    /// when the app calls them, and lets a held `changes()` follow its
    /// events. A second opener of one store gets a reading handle,
    /// and its `changes()` watch for the writer's saves.
    ///
    /// Throws `MarfaError.store` when the store's lock file exists but cannot
    /// be opened for writing, rather than opening a copy that holds a lock it
    /// cannot keep. Throws `SignInError.notSignedIn` for a server made from a
    /// credential whose sign-in the keychain no longer holds.
    ///
    /// A store another build of the core made is refused with `MarfaError.wrongSchema`, whose `unsent` counts the
    /// writes the server has not taken, which only that build can send. With `ifRefused` left at `.keep`, the
    /// store is left as it is. With `.replace`, a refused store that holds no such write is replaced by an empty
    /// one of this build's shape and opened. A store that opens as it is, or a path with none, is opened as with
    /// `.keep`. Unsent writes are never given up: a refused store that holds any, or whose count cannot be read,
    /// is left as it is and the open throws `wrongSchema` with the count. To give them up, show the person the
    /// writes, call ``remove(store:confirming:)`` with the ``unsentWrites(in:)`` it read, and open again.
    /// `.replace` also leaves the store as it is and throws `readingHandle` while another process writes it.
    ///
    /// A store SQLite cannot read is refused with `MarfaError.storeDamaged`, which names the store and counts its unsent
    /// writes where the queue can be read. ``unsentWrites(in:)`` lists the writes of a refused store of either kind,
    /// ``setAsideDamaged(store:)`` keeps a damaged store beside itself and carries what it can read, and
    /// ``removeLosingAll(store:)`` gives it up only if the queue is unreadable or empty. A readable queue holding
    /// writes needs ``remove(store:confirming:)`` with the list the person agreed to lose.
    ///
    /// A replacement keeps the files the copy downloaded, because they are kept by content and not by the store,
    /// and the file budget the old store recorded. What only the old store held does not stay: pins, the position
    /// in the server's events and the declared types. Hydrate the new copy as you would a new one.
    ///
    /// A store made against a server at another address opens, and keeps its writes. The open does not ask the
    /// server. The first call that does, such as ``hydrate(types:tier:edgeTypes:)``, first asks which instance
    /// answers: where it is the one the store was made against, the store follows it to the new address, and
    /// otherwise the call throws `wrongServer` without sending its request. To start again on this server, read
    /// `queue` for what would be lost, close the copy, read ``unsentWrites(in:)`` and call
    /// ``remove(store:confirming:)``.
    ///
    /// `fileBudget` chooses the budget of the cache of fetched files, as ``Blobs/setBudget(_:)`` does, trimming to
    /// it before this returns; left `nil`, the copy keeps the choice its store holds, which is the default
    /// budget for a new store. A second opener of a store is a reader and cannot set it: opening with a
    /// `fileBudget` then throws `readingHandle`, and the store is released. When the budget cannot be set once a
    /// refused store is replaced, this throws `store`, saying so, with the copy closed and the new store in place:
    /// open it again and call ``Blobs/setBudget(_:)``.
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
                // The core counts again under the writer lock, so a write queued since is never replaced.
                do {
                    return (try Core.replaceRefused(path: path, url: url, key: key, renewer: renewer), true)
                } catch let refusal as MarfaCore.MarfaError where refusal.isLostReplacementRace {
                    // Another process replaced the store first and holds, or has since released, a healthy one.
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

    /// Removes the store at `store`.
    ///
    /// It removes the store, its log, the files it fetched and its writer lock, and nothing else beside it. A store
    /// of any schema goes, including one ``open(store:server:fileBudget:ifRefused:)`` refuses with `wrongSchema`. A symbolic
    /// link at one of those names is unlinked, never what it leads to.
    ///
    /// `unsent` is what ``unsentWrites(in:)`` answered: the writes the server has not taken that the person was
    /// shown and agreed to lose. The removal holds the store's writer lock throughout and reads the store's unsent
    /// writes again under it, so no write can be queued, answered or changed between the check and the removal. Close
    /// every copy of the store in this process first.
    ///
    /// Leaves everything as it is and throws `unsentDiffers`, carrying how many the store holds now, unless those
    /// writes are exactly the ones `unsent` was read with, in every field: a write added or answered, or one whose
    /// body or verdict changed under the same id, refuses it, and so does a store whose writes cannot be read. Read
    /// ``unsentWrites(in:)`` again, show the person the new writes and ask again. Throws `readingHandle` while
    /// another process, or another open copy in this one, writes the store, and `invalid` for a folder's store,
    /// bound or not.
    ///
    /// A reading helper, such as one opened with ``openReader(store:)``, does not stop the removal and keeps
    /// showing the old copy until it reopens. With no store at `store`, ``unsentWrites(in:)`` shows no writes, and
    /// removing with its answer takes what an interrupted removal left there.
    public static func remove(store: URL, confirming unsent: UnsentWrites) async throws {
        let path = store.path
        let confirmation = unsent.confirmation
        try await background { try removeStore(path: path, confirmation: confirmation) }
    }

    /// Sets the budget the app opened the copy with.
    ///
    /// Closes the copy and throws if that fails. A replacement is done by then, so its error says the store was
    /// replaced, rather than leaving the caller to take the store for the refused one.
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

    /// Opens a store another process writes, to read it only.
    ///
    /// It never takes the writer role, so a helper started first cannot lock
    /// the app out, and it refuses a path where no store has been made.
    public static func openReader(store: URL) async throws -> WorkingCopy {
        let core = try await background { try Core.openReader(path: store.path) }
        return WorkingCopy(holder: CoreHolder(core), hasServer: false)
    }

    /// The role the copy holds, which is the last one it held once closed.
    public var handle: Handle { holder.handle }

    public func status() async throws -> Status {
        try await holder.run { core in Status(try core.status()) }
    }

    /// Replaces the copy with every item of `types` at `tier`, one tier or
    /// `.all` for both, with their tags and the edges going out from them.
    /// `edgeTypes` also holds each named edge type whole, whichever of its
    /// endpoints the item slice holds.
    ///
    /// `["*"]` alone is every type but the hidden ones, `system.*` and `app.*`, hydrated in one pass with no need to
    /// read the catalog and name its types first. Beside hidden types it adds them, and beside a visible type it
    /// throws `invalid`.
    ///
    /// While the call runs, `status()` says how far it has got in `itemsListed` against `itemsExpected`, and a
    /// list or search answers the rows that have arrived, marked `.partial`, while a read of a view throws
    /// `hydrationIncomplete`. A hydration that was interrupted carries on from the page it reached when its slice
    /// is unchanged; the report says whether it did (`resumed`) or why it started again (`restarted`).
    ///
    /// A copy whose cursor the server's event log let go (`status().hydration` is `.stale`) is filled again over the
    /// rows it holds, which reads answer meanwhile marked `.stale`, except a read of a view, which throws; the report
    /// says `inPlace`. Until a fill completes, writes to items (file items and attaches included) are queued, to a
    /// row the copy holds or a new one, and edge writes throw `hydrationIncomplete`.
    ///
    /// The copy runs one hydration at a time. A call made while another runs, such as the refill a held `changes()`
    /// stream starts, waits for it and then runs. When the one it waited for completed over the same slice under
    /// the same key and the copy is still whole, the call returns that hydration's report instead of filling the
    /// copy again. A hydration also waits for a `catchUp()` that is running.
    ///
    /// With `inPlaceOnly`, the call fills the copy only in place, and never removes a row, an edge or a file. Where
    /// the hydration would not be a refill, or would clear the copy, it throws before it changes anything:
    /// `instanceChanged` for a copy built from another instance, and otherwise `copyExpired` with the reason
    /// `not_stale` for any other copy that is not stale, `reach_changed` for another reach, `slice_changed` for
    /// other types, tier or edge types, and `head_past_log` for a server restored behind the copy. The copy, its
    /// queue and its hydration state stay as they were, so an app can ask the person whether to hydrate afresh or
    /// to keep the copy stale. A server that refuses the credential or the reach of a stale copy ends it all the same, and
    /// `status().hydration` tells the two apart: `.stale` is a copy kept, `.expired` a copy ended.
    ///
    /// The call announces `.refreshed(.hydrated)` when it completes, and `.refreshed(.unfinished)` when it fails or
    /// is canceled, because the rows it wrote stay.
    public func hydrate(types: [String], tier: SliceTier, edgeTypes: [String] = [], inPlaceOnly: Bool = false)
        async throws -> HydrateReport
    {
        let (began, key) = (lifecycle.streamsLetGo(), lifecycle.keyEpoch)
        let report = try await feed.hydrate(
            types: types, tier: tier.core, edgeTypes: edgeTypes, inPlaceOnly: inPlaceOnly
        ) { [lifecycle] outcome in
            switch outcome {
            case .success:
                lifecycle.pulled(keyEpoch: key, began: began)
            case .failure(let error):
                // An in-place hydration refused for the copy it found leaves that copy as it was, so only a refused
                // key or a failure that may mend says anything about the follow.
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
    /// An app declares only types under `app.`, such as `app.<app>.<name>`: any other id is refused `invalid`.
    ///
    /// Offline creates are checked against them before the first hydration.
    /// Hydration registers any the instance lacks and reports refusals.
    public func declareTypes(_ types: [JSONObject]) async throws {
        try await holder.run { core in try core.declareTypes(types: types.map(\.core)) }
        feed.announce(Change(origin: .refreshed(.catalog), itemId: nil, edgeId: nil))
    }

    /// Reads the declarations stored in this copy, each with the empty `fields` and the `version` a
    /// registration needs filled in where the app left them out.
    public func declaredTypes() async throws -> [JSONObject] {
        try await holder.run { core in try core.declaredTypes().map(JSONObject.init) }
    }

    /// Reads and holds an item whatever the slice says of it.
    ///
    /// An item in the bin is not pinned: it throws `notFound` with the code
    /// `trashed`, so the app can offer to restore it. One the server does not
    /// hold throws `notFound` with the code `not_found`.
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

    /// Reads the type catalog again, then applies every event since the
    /// last hydration or catch-up.
    ///
    /// A catch-up that applied no event can still have moved rows, which `readOnlyHeld` counts; every held stream is
    /// told `.refreshed(.caughtUp)` for either, and `.refreshed(.tables)` for a held table it filled or changed.
    ///
    /// Once the events have committed, the catch-up fills each held table that is not whole. A fill that cannot
    /// reach the server does not fail the call: it answers success, and ``CatchUpReport/tables`` names the failure
    /// and counts the tables left owed for the next catch-up or follow.
    ///
    /// A catch-up made while a hydration runs, such as the refill a held
    /// `changes()` stream starts, waits for it and then catches up from the
    /// cursor it left.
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
    /// An `app.*` or `system.*` item is hidden: a search leaves it out unless `filters.types` names its type, or a
    /// hidden type above it, exactly. A wildcard such as `app.acme.*` opens none.
    ///
    /// While a hydration fills the copy the hits are those of the rows that have arrived, and `completeness` says
    /// `.partial`.
    public func search(_ query: String, filters: SearchFilters = SearchFilters(), limit: Int = 20) async throws
        -> Rows<SearchHit>
    {
        try await holder.run { core in
            try core.search(query: query, filters: filters.core, limit: UInt32(clamping: limit)).answer
        }
    }

    /// What changes in the copy while the stream is held, to read again by.
    ///
    /// Each change arrives as it happens, uncoalesced, and a stream that stops stays stopped. For an app that shows
    /// the copy, ``updates()`` coalesces these changes and keeps the follow going.
    ///
    /// A server event the copy applied arrives as `.server`, naming the
    /// event's type and the item or edge it was about. A held stream that
    /// moved the ``Item/readOnly`` of rows arrives as `.server` with the event
    /// `item.updated` and no `itemId`, since no event brought those rows and
    /// there can be as many as the copy holds: read the copy again. A catch-up
    /// or a held stream that read a changed type catalog arrives as
    /// `.refreshed(.catalog)`, naming neither.
    ///
    /// The copy says what became of the server: `.serverUnreachable` with
    /// the failure when the follow cannot have its stream, and
    /// `.serverReachable` as soon as a request reaches the server again: the
    /// follow's, a hydration's or catch-up's that succeeded, or a drain's that
    /// answered a write. Each is told once for each change, however often the
    /// follow starts again, and a stream added while the server is
    /// unreachable is told so first. A copy that reaches its server at once
    /// says neither.
    ///
    /// A held stream drains the writes queued meanwhile once, when its follow
    /// next has its stream after the server was lost or after a drain left a
    /// write undelivered, even one the app started or one from an earlier launch.
    /// The app has nothing to start on `.serverReachable`. The drain ends in
    /// `.queueDrained` with its report, or in `.queueNotDrained` with why it
    /// stopped, and the answers it had recorded stay recorded. For
    /// `.queueDrained`, each write with a verdict is told as `.answered`, as
    /// for a drain the app starts. A `.queueNotDrained` error carries no
    /// per-write notifications; read the queue for answers recorded before
    /// the error. A copy opened without a server, and a reader, drain nothing.
    ///
    /// A writer with a server follows the server's events only while at least
    /// one stream is held. A hydration or catch-up takes the stream for its
    /// duration and gives it back, and no stream is told of the gap. A reader
    /// is told each save the writer makes.
    ///
    /// When the follow finds that the server's event log has let the copy's
    /// cursor go, as it can while a Mac sleeps, `status().hydration` is
    /// `.stale` and the copy fills itself again over the slice it holds, as
    /// `hydrate` does, telling the streams `.refreshed(.hydrated)`, and the
    /// follow carries on. It does so only while the key is the one the follow
    /// used, and the core keeps every row, queued write and file the copy
    /// holds: it refuses the fill in place, before it changes anything, when
    /// it could not. An attempt the network or the server fails is told
    /// `.refreshed(.unfinished)` and tried again after one second, then
    /// further apart, up to five minutes apart. A copy the app is hydrating,
    /// or has made whole, is left to that hydration.
    ///
    /// Otherwise every stream is told `.stopped`: when the follow stops with
    /// any other error, when the server refuses the refill, when the core
    /// refuses to fill in place (`instanceChanged` for another instance at the
    /// copy's server, `copyExpired` with the reason
    /// `reach_changed` for a reach other than the one the copy was built under, `slice_changed`,
    /// `head_past_log` for a server restored to an earlier point, or
    /// `not_stale` for a copy that is not waiting to be filled again), and
    /// when the copy was already stale as the follow began, such as after
    /// ``use(_:)`` or on a store opened stale (`copyExpired` with the reason
    /// `catchup_too_old`). For a `.stale` copy, hydrate the same slice to fill
    /// it again. A stopped stream stays stopped until the app's next hydration
    /// or catch-up, or until a stream is asked for while none is held. On a
    /// store that holds no completed hydration the follow waits, asking the
    /// server nothing, until one completes. Local writes and declarations
    /// still notify the writer's streams. `status().hydration` says which.
    /// A reader keeps reading and tells `.saved` once it reads a changed
    /// SQLite data version. The stream takes its place in that watch just after this
    /// returns, off the caller's thread, so a reader's stream is told one extra `.saved` once it has its place,
    /// for any save made before then. A stream the core's own fault ended is told
    /// `.stopped` and then finishes, as one the core refused does: ask for a new
    /// one.
    public func changes() -> AsyncStream<Change> {
        let (stream, continuation) = AsyncStream<Change>.makeStream()
        // Set before the stream is added: one finished in between would keep
        // a handler set after, and with it the feed and the core.
        let token = UUID()
        continuation.onTermination = { [feed] _ in feed.remove(token) }
        _ = feed.add(continuation, as: token)
        return stream
    }

    /// What to read again as the copy changes, and what the copy is doing with its server, for as long as the
    /// sequence is held.
    ///
    /// The first update asks to read everything and says the copy's ``CopyConnection``. Each later one names what
    /// changed since the one before, including items, edges, held tables, the queue, views, and the type catalog.
    /// At most one update waits while the app reads. It includes all pending changes, or ``Reread/everything``
    /// when more than 1,000 items, 1,000 edges, or 1,000 tables changed. An update can also carry no
    /// reread, when only its `connection`, `fill` or `lastSynced` changed. Iterate the sequence once; ask again for
    /// another consumer.
    ///
    /// While any sequence is held, a writer with a server follows the server's events, as a held ``changes()``
    /// stream makes it, and keeps the follow going:
    ///
    /// - It catches up as the first sequence begins, and says `.following` only once the server has answered: a
    ///   catch-up or a hydration that succeeded, or, while the copy is `.offline` or `.connecting`, a server event.
    /// - A failure that may mend itself, such as the network or a server error, is `.offline`. The core retries the
    ///   follow itself; a catch-up this sequence made that failed is made again after 5 seconds, then further apart,
    ///   doubling up to 5 minutes apart, and never sooner than a rate limit's `retryAfterSeconds` asks. A follow that
    ///   ran 5 minutes since it last failed starts again from 5 seconds.
    /// - A follow the core stopped with any other error is `.stopped`, and a catch-up is tried every 5 minutes, since
    ///   the server may change. So is the app's own ``catchUp()`` or ``hydrate(types:tier:edgeTypes:inPlaceOnly:)``
    ///   that fails with such an error while the copy follows, and one that fails on a copy without a completed
    ///   hydration leaves it `.needsHydration` with the error. An error the app's arguments caused, a canceled call,
    ///   a call made during a key change, a call that began under a key since replaced, and an app's call that fails
    ///   with a failure that may mend itself while the copy is `.stopped` change nothing, and neither does such a
    ///   failure of the five-minute retry, which is made again after five minutes. A server
    ///   event does not make a stopped copy `.following`; a catch-up or a hydration that succeeds, the app's or the
    ///   retry's, does.
    /// - When the core's own fault ends the follow, the sequence still hears the copy's own writes, and the server's
    ///   events again once a catch-up succeeds and the follow starts again.
    /// - A refill of a stale copy is `.connecting`, and `.offline` while a failure that may mend itself holds it up;
    ///   it is tried again by itself, never sooner than a rate limit asks.
    /// - A reader is `.local` while it watches the writer's saves. When the core ends that watch on a fault, the
    ///   reader is `.stopped` and takes the watch again after the same waits as `.offline`, then asks to read
    ///   everything. A reader's first update arrives once it has its place in the watch, which can wait behind
    ///   the copy's other calls, so a save made after the sequence is asked for is never missed.
    /// - A key or sign-in the server refused is `.keyRefused`, and nothing is tried until ``use(_:)``, which catches up at
    ///   once with the new sign-in.
    /// - A copy that must be hydrated first is `.needsHydration`, and the app hydrates it; nothing else is tried until
    ///   a hydration completes. When the app's own hydration or catch-up of such a copy fails with a failure that may
    ///   mend itself, the copy is `.offline`, waits as above, and is `.needsHydration` again, so the app hydrates
    ///   again; a server event does not show it following in the meantime.
    /// - A drain, the app's or the follow's, that left writes undelivered while the copy follows is made again after
    ///   the same waits, honoring the report's `retryAfterSeconds`. The app still drains after its own writes.
    ///   A drain that ended under a key since replaced, or a result the old key's follow told after the change,
    ///   says nothing of the new key and changes nothing.
    ///
    /// While a hydration runs, each update carries its `fill`, read every half second, and asks to read everything
    /// as rows arrive. Releasing every sequence stops the follow and every retry. ``close()`` ends each sequence
    /// with an update whose connection is `.closed`; a sequence asked for after it delivers that update alone.
    public func updates() -> CopyUpdates {
        lifecycle.updates()
    }

    /// Ends every stream `changes()` and every sequence `updates()` handed out, stops what feeds them, and
    /// releases the store, so another opener of it can take the writer role
    /// once this returns.
    ///
    /// Calls already running finish first, so this takes as long as the
    /// slowest of them. Every call made after it begins, on the copy or any of
    /// its parts (`items`, `queue` and the rest), throws `MarfaError.closed`,
    /// from the moment it is called, even while the streams are still ending,
    /// and a call racing `close()` either completes or throws it. Closing a
    /// closed copy does nothing, and a second `close()` made while the first is
    /// running returns only once the store is released.
    public func close() async {
        holder.refuseNewCalls()
        lifecycle.close()
        await feed.close()
        await holder.close()
    }

    /// Gives the copy a new sign-in or key for its server: the store is closed and
    /// opened again with the token of `server`, and the copy goes on with it.
    ///
    /// A server made from a credential keeps renewing: the copy renews its access token as it did when opened, now
    /// through `server`'s credential. A server made from a key has nothing to renew. Either may replace the
    /// other. Confirming an active sign-in of the same credential needs no call: the next renewal reads the
    /// tokens kept by the confirmation. After `signedOut` or `.keyRefused`, call this method even if the
    /// credential is unchanged.
    ///
    /// If the new sign-in changes the copy's reach, `updates()` reports `.needsHydration`; hydrate the copy
    /// again. Its queued writes remain.
    ///
    /// The core holds the token in memory only, as when opening. Held `changes()`
    /// streams keep going: a follow stopped by the old sign-in, such as an
    /// `unauthorized` one, starts again with the new one, and a stream is
    /// told nothing of the change itself, except that a reader's stream is told
    /// one `.saved` once the change ends, to read again, since a save by the
    /// writer meanwhile may have gone unseen.
    ///
    /// The store cannot be reopened while a call is running, so this waits for
    /// the slowest running call, and from the moment it starts until the new
    /// token is in use every call on the copy, new ones included, throws
    /// `keyChanging`: ask again. The role the copy holds, `handle`, is taken again,
    /// so it is a reader if another opener took the writer role in between.
    ///
    /// Throws `noServer` for a copy opened without a server, `wrongServer` for a server at another address than
    /// the copy's, `SignInError.notSignedIn` for a credential whose sign-in the keychain no longer holds, and
    /// `closed` for a closed copy, or one closed while this ran. In each of these but the last, nothing changes.
    /// When the store cannot be opened again the error is thrown and the copy is closed, its streams ended.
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
            lifecycle.keyChanged()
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
            lifecycle.keyChanged()
            throw error
        }
        lifecycle.keyReplaced()
        // The feed takes its places in the new core through the holder, which refuses calls until the key change ends.
        holder.endKeyChange()
        feed.resume(readsOnly: holder.handle == .reader)
        lifecycle.keyChanged()
    }
}

extension DrainReport {
    /// What a drain tells a held stream: each write it answered, then that rows
    /// may have changed.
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
        /// The follow cannot have its stream, for this failure: the network,
        /// a rate limit, a failing server, or a refusal naming no contract.
        /// It keeps asking, at a falling rate, and is told once however many
        /// attempts fail.
        case serverUnreachable(MarfaError)
        /// A request reached the server after `.serverUnreachable`: the follow
        /// has its stream, or a hydration, catch-up or drain was answered. A held
        /// stream whose follow has its stream drains the queue now, and tells
        /// how it ended.
        case serverReachable
        /// The drain the follow ran when the server came back ended, and this
        /// is what it did. Told after the `.answered` and `.refreshed(.drained)`
        /// of the writes it answered.
        case queueDrained(DrainReport)
        /// The drain the follow ran when the server came back stopped with
        /// this error. The answers it had recorded stay recorded, and the
        /// writes it did not reach stay queued for the next drain.
        case queueNotDrained(MarfaError)
        /// A drain answered this write; `itemId` and `edgeId` name what it
        /// wrote. Told for each write with a verdict, before the drain's
        /// `.refreshed(.drained)`.
        case answered(DrainVerdict)
        /// The writer saved; a reader should read again.
        case saved(dataVersion: Int64)
        /// Many rows may have changed at once.
        case refreshed(Refresh)
        /// What fed the stream stopped with this error. Local writes are
        /// still told.
        case stopped(MarfaError)
    }

    public enum Refresh: Sendable, Hashable {
        /// Everything may have changed, the type catalog included.
        case hydrated
        /// A hydration failed or was canceled part way. The rows it wrote stay, so a reader should read again, and
        /// nothing about the copy's follow is learned from it.
        case unfinished
        case caughtUp
        case drained
        case withdrawn
        /// Answered or refused writes left the queue, through `forgetAnswered()`,
        /// `forgetAnswered(ids:)`, `takeAnswered()` or `discard(_:)`; read the queue again.
        case forgotten
        case pinned
        case unpinned
        /// An item, named by `itemId`, was purged and left the copy.
        case purged
        /// Items were moved to the bin by ``Items/trash(_:)``; read the copy's rows again.
        case trashed
        /// A folder's settings, named by `itemId`, were created, changed or
        /// revoked; the copy holds the answer where its slice or a pin takes it,
        /// and otherwise at its next catch-up.
        case folderWritten
        /// A view, named by `itemId`, was created or changed; the copy holds the answer where its slice or a pin
        /// takes it, and otherwise at its next catch-up. A deleted view is told as `.purged`.
        case viewWritten
        /// The app replaced its declarations, or a refresh read a changed
        /// item type or edge type catalog; read `catalog` again.
        case catalog
        /// The copy's held tables or their rows changed. Read ``Tables/held()`` and the rows again.
        /// A follow that fills a table sets ``Change/itemId`` to the item's ID. A catch-up lists the tables it
        /// changed in ``CatchUpReport/changedTables``.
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
    /// An `app.*` or `system.*` item is hidden: a list leaves it out unless `filters.types` names its type, or a
    /// hidden type above it, exactly. A wildcard such as `app.acme.*` opens none. A list of the bin's state alone
    /// shows hidden items.
    ///
    /// While a hydration fills the copy the list holds the rows that have arrived, and `completeness` says
    /// `.partial`.
    public func list(_ filters: ListFilters = ListFilters(), sort: Sort? = nil) async throws -> Rows<Item> {
        try await holder.run { core in try core.list(filters: filters.core, sort: sort?.core).answer }
    }

    /// `nil` for an item in the bin or not held.
    ///
    /// While a hydration fills the copy, an item not held yet may still arrive, so asking for it throws
    /// `hydrationIncomplete` rather than answering `nil`.
    public func get(_ id: String) async throws -> Item? {
        try await holder.run { core in try core.get(id: id).map(Item.init) }
    }

    /// The ID of the item a conflicted copy was made from: the item its
    /// `derived-from` edge points to.
    ///
    /// `nil` unless `id` is a held item, outside the bin, tagged
    /// `conflicted-copy` and linked. The original may be an item the copy
    /// doesn't hold.
    public func original(ofConflictedCopy id: String) async throws -> String? {
        try await holder.run { core in try core.originalOfConflictedCopy(id: id) }
    }

    /// The held conflicted copies made from an item.
    ///
    /// Copies in the bin are left out. Oldest link first. The item itself need
    /// not be held.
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

    /// Refused unless `edit.baseVersion` is the version the copy holds.
    public func update(_ id: String, _ edit: Edit) async throws -> QueuedWrite {
        try await write { core in try core.updateItem(id: id, edit: edit.core) }
    }

    /// Queues an edit based on a version older than the one the copy holds.
    ///
    /// The server merges it against what was read, unless `edit.exact` is set.
    /// An editor that held a row while the copy caught up saves this way.
    public func updateAsRead(_ id: String, _ edit: Edit) async throws -> QueuedWrite {
        try await write { core in try core.updateItemAsRead(id: id, edit: edit.core) }
    }

    /// Moves an item to the bin, and queues the delete.
    public func delete(_ id: String) async throws -> QueuedWrite {
        try await write { core in try core.deleteItem(id: id) }
    }

    /// Destroys an item in the bin on the server now, and takes it, its
    /// edges and its pin out of the copy once the server accepts it.
    ///
    /// Never queued: it needs the server, and the key needs `items.purge` and
    /// write on the item's type. It is sent at `version`, the version the
    /// person was shown, such as a ``BinPage`` item's, or else the version the
    /// copy holds, so an item changed elsewhere since throws `versionConflict`.
    ///
    /// Refused before anything is sent: an item the copy does not hold, with
    /// no `version`, throws `notFound` with the code `not_held`; one the copy
    /// shows outside the bin, such as one whose restore is queued, throws
    /// `validation` with the code `invalid_transition`; and one with a write
    /// still waiting throws `invalid`. Offline it throws `network` and a copy
    /// with no server throws `noServer`. On every failure the copy and the
    /// queue stay as they were. A `network` failure after the request went
    /// out may follow a purge the server made, which its event then shows.
    public func purge(_ id: String, version: Int64? = nil) async throws {
        try await holder.runBlocking { core in try core.purgeItem(id: id, version: version) }
        feed.announce(Change(origin: .refreshed(.purged), itemId: id, edgeId: nil))
    }

    /// One page of the server's bin, newest change first: its items in the
    /// bin, whatever the copy's slice, read online and held nowhere in the
    /// copy.
    ///
    /// Each item's `updatedAt` stands for when it went to the bin; the server
    /// answers no time of its own for that, and a write to an item in the bin
    /// moves it too. `limit` is held to 1 through 100, and a page may come
    /// back short, or empty, with a `nextCursor` still to follow. Pass the
    /// page's `nextCursor` as `after` for the next page. Offline it throws
    /// `network`, and a copy with no server throws `noServer`: the copy never
    /// answers for the bin. Restore an item with
    /// ``restore(_:)`` and destroy it with ``purge(_:version:)``.
    public func bin(type: String? = nil, after cursor: String? = nil, limit: Int = 50) async throws -> BinPage {
        try await holder.runBlocking { core in
            BinPage(try core.bin(type: type, cursor: cursor, limit: UInt32(clamping: limit)))
        }
    }

    /// Takes an item out of the bin, and queues the restore.
    ///
    /// An item the copy holds shows as restored at once. One it does not
    /// hold, such as an item read from ``bin(type:after:limit:)`` or one whose
    /// delete was answered, is restored by id: queued, shown nowhere until
    /// the server answers, and held once the answer or its event brings it
    /// where the slice or a pin takes it.
    public func restore(_ id: String) async throws -> QueuedWrite {
        try await write { core in try core.restoreItem(id: id) }
    }

    /// Queues a move from the state the copy shows.
    ///
    /// Pass the state the person saw as `from` to refuse a stale move before queuing it. A local mismatch throws
    /// `MarfaError.validation` with code `state_conflict`. If the item moves on the server before the queue drains,
    /// the write's refused verdict carries the server's code and message.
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
    /// Queues the writes of `attach(to:file:_:)` and an edit of the body, which
    /// reads back as a `references` edge from the item to the file. The edit
    /// is based on the body and version the copy holds, as `update(_:_:)`'s is,
    /// so a body another device changes first is answered as the type's merge
    /// policy says: `conflicted` for a note. Where the file's title cannot name
    /// it alone in an embed, such as a title given in `attachment` that another
    /// attachment has or a name that ends in a document's extension like `.txt`,
    /// the body is left as it was.
    ///
    /// The body is read and written in two core calls, so an edit of the same
    /// body queued while this one runs is replaced, not merged: make an item's
    /// body edits one after another.
    ///
    /// Throws `EmbedFailure`, with the attachment, where the file was attached
    /// and the body step failed; any other error means nothing was written. To
    /// place the embed elsewhere, attach the file and write `Attached.embed`
    /// where it belongs.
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
    /// A link or an embed names the item it resolves to, or says why it names
    /// none: `pending` until the server's lookup has answered, `missing`,
    /// `ambiguous` or `refused`. An embed resolves to the file item that holds
    /// the bytes. Throws `notFound` for an item the copy does not hold.
    public func links(in id: String) async throws -> BodyLinks {
        try await holder.run { core in BodyLinks(try core.bodyLinks(id: id)) }
    }

    /// The text that embeds `file`, an attachment of the item `id`, in that item's body: `![[title]]`.
    ///
    /// Throws `notFound` where the copy does not hold the item or the file, and
    /// `invalid` where `file` is not a file item, is not attached to the item,
    /// or has a title that cannot name it alone.
    public func embedText(of file: String, in id: String) async throws -> String {
        try await holder.run { core in try core.embedText(id: id, file: file) }
    }

    /// Adds `file` as an item of its own, attached to nothing, with a tag write for each of `tags`.
    ///
    /// Queues the upload of the bytes and a file item that names them, then one write per tag; `Added` holds the
    /// first two. `attachment` fills in what the file does not say, as for ``attach(to:file:_:)``.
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
    /// A hydration holds the edges going out from the slice's items, so an
    /// edge from an item outside it is held only when its type was hydrated
    /// whole or the copy pinned its source item.
    public func to(_ id: String) async throws -> [Edge] {
        try await holder.run { core in try core.edgesTo(id: id).map(Edge.init) }
    }

    /// Every edge of one type the copy holds, unsent ones included, oldest
    /// first: edges going out from held items and edge types hydrated whole.
    public func ofType(_ type: String) async throws -> [Edge] {
        try await holder.run { core in try core.edgesOfType(edgeType: type).map(Edge.init) }
    }

    /// Queues an edge.
    ///
    /// Refuses, before it queues anything, an edge the server would refuse for what the copy holds, as ``check(from:to:type:properties:id:)``
    /// describes, with the server's code.
    ///
    /// Throws `hydrationIncomplete` until the copy is whole, as ``update(_:_:)`` and ``delete(_:)`` do: a fill under
    /// way, or a stale copy's refill, leaves the edges it has not yet read unknown.
    public func create(
        from source: String, to target: String, type: String, properties: JSONObject = [:],
        id: String? = nil
    ) async throws -> QueuedWrite {
        let draft = Self.draft(from: source, to: target, type: type, properties: properties, id: id)
        return try await write { core in try core.createEdge(draft: draft) }
    }

    /// Throws what ``create(from:to:type:properties:id:)`` would throw for the same arguments now, and queues nothing.
    ///
    /// It judges the edge from the catalog, items and edges the copy holds, makes no request and needs no server,
    /// and refuses as the server does, in the server's order:
    ///
    /// - An edge from an item to itself throws `validation` with the code `edge_cycle`.
    /// - An end in the bin throws `notFound` with the code `item_not_found`.
    /// - An end of a type the edge type does not admit, then nesting under a flat edge type, throws `validation`
    ///   with the code `edge_constraint_violation`.
    /// - An edge of the same type, from end and to end as one the copy shows throws `edge_constraint_violation`
    ///   with `details.constraint` `"duplicate"`.
    /// - An end that already holds the one edge of the type it may, such as a to end that has a `parent-of` parent,
    ///   throws `edge_constraint_violation` with `details.constraint` `"cardinality"`, naming the full end in
    ///   `details.from_id` or `details.to_id`.
    /// - A cycle through edges the copy holds throws `edge_cycle`.
    ///
    /// ``MarfaError/validation(code:message:details:server:)`` describes the `details` each refusal carries. The edges
    /// counted are those the copy shows: the server's, with the copy's own waiting creates and moves where they will
    /// stand, and none a waiting delete removes. An edge the copy still shows only because of a write the server
    /// refused is not counted until the copy reads the server's row again.
    ///
    /// Returning is not the server's verdict. Where the copy does not hold what decides a refusal, such as an edge
    /// or a cycle outside its slice, the check returns and the server judges the queued edge.
    ///
    /// Throws `hydrationIncomplete` until the copy is whole, as ``create(from:to:type:properties:id:)`` does.
    public func check(
        from source: String, to target: String, type: String, properties: JSONObject = [:], id: String? = nil
    ) async throws {
        let draft = Self.draft(from: source, to: target, type: type, properties: properties, id: id)
        try await holder.run { core in try core.checkEdge(draft: draft) }
    }

    /// Throws what ``update(_:_:)`` would throw for a move of one end of the edge `id` now, and queues nothing.
    ///
    /// Use it to tell, before the person tries, whether an edge's from end or to end may move to another item, such as
    /// whether a drop target can take an item's one parent. It refuses as ``EdgeEdit`` describes, whatever version an
    /// edit would carry: a move onto an item whose end already holds the one edge of the type it may throws
    /// `validation` with the code `edge_constraint_violation` and `details.constraint` `"cardinality"`. It throws
    /// `notFound` with the code `edge_not_found` for an edge the copy does not hold. A move onto the end the edge
    /// already holds changes nothing and returns.
    ///
    /// Returning is not the server's verdict, which a queued move still meets.
    ///
    /// Throws `hydrationIncomplete` until the copy is whole, as ``update(_:_:)`` does.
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
    /// Refused unless `edit.baseVersion` is the version the copy holds. An edge
    /// the copy shows moved stays at its new end, read from either end, until
    /// the server answers. A move to an item whose create is still queued waits
    /// for that create. See ``EdgeEdit`` for the refusals a move can meet, which ``check(_:moving:)`` answers first.
    ///
    /// Returns `nil`, and queues and announces nothing, for an edit that names
    /// no property and no end other than the ends the copy holds: the server
    /// would raise the edge's version for a change that never happened.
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
    /// Adding several tags takes one call for each, and each is checked on
    /// its own: a call that would add a tag to an item that would then hold more
    /// than 100 throws `validation_error`, and the tags added before it stay
    /// added and queued.
    /// To set every tag in one write, use ``Metadata/replaceTags(of:with:)``.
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
    /// The copy holds no extension namespaces, so only you know what you read. Pass `readRevision`, the `revision`
    /// a read of the namespace answered, including the one it answers for a namespace the item does not hold, to
    /// write only over what you read: the server then refuses the write if the namespace changed since, and the drain blocks it
    /// `conflict_unresolved` with your value kept in the queue. With none, the write replaces the namespace as it
    /// stands. A released write is sent with none.
    ///
    /// Throws `MarfaError.invalid` for an empty `readRevision`.
    public func write(
        _ namespace: String, _ body: JSONObject, on id: String, readRevision: String? = nil
    ) async throws -> QueuedWrite {
        try await queued(holder, feed) { core in
            try core.writeExtension(id: id, namespace: namespace, body: body.core, readRevision: readRevision)
        }
    }

    /// Queues one write that removes the namespace, guarded by `readRevision` as ``write(_:_:on:readRevision:)``
    /// is.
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

    /// Calls `body` with where a blob's bytes are held, fetching them first
    /// when they are not.
    ///
    /// The file stays in the cache until `body` returns or throws, however
    /// many other blobs are fetched meanwhile and whatever the cache budget.
    /// Once it returns, a later trim can take the file, so read it inside
    /// `body` and copy it out if it must outlast the call.
    ///
    /// A reader, or a copy without a server, throws `bytesAbsent` instead of
    /// fetching.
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

    /// The cache of fetched files: its setting, the budget in force, the bytes held, and the attachments kept
    /// outside the budget.
    ///
    /// Read from the copy with no request, as `status().fileCache` is. `attachments` is `nil` from the start of a
    /// hydration until one completes, and where the cache could not be read.
    public func cache() async throws -> FileCache {
        try await holder.run { core in FileCache(try core.fileCache()) }
    }

    /// Chooses how the cache's budget is set, trims the cache to it at once, and returns the bytes the trim took.
    ///
    /// The choice is kept in the store, so a copy opened again uses it. Files attached to items the copy holds
    /// stay outside the budget, and a file being read inside ``withFile(_:isolation:_:)`` is never trimmed. Throws
    /// `readingHandle` for a reader.
    public func setBudget(_ budget: FileBudget) async throws -> UInt64 {
        try await holder.run { core in try core.setFileBudget(budget: budget.core) }
    }

    /// Trims the cache to its budget now.
    ///
    /// Returns the bytes it took. Throws `readingHandle` for a reader.
    public func trim() async throws -> UInt64 {
        try await holder.run { core in try core.trimFiles() }
    }

    /// Removes every file the cache holds that the device can fetch again, and leaves the file budget as it was.
    ///
    /// Returns the bytes it took. It keeps the bytes of attachments, of queued uploads and of files being read inside
    /// ``withFile(_:isolation:_:)``, and the partial files a fetch holds. Where the cache cannot be read, it takes
    /// nothing and throws `store`. An attachment made while the files go can lose its bytes, which the next
    /// ``fetchKept()`` brings back. Throws `readingHandle` for a reader.
    public func removeFetchedFiles() async throws -> UInt64 {
        try await holder.run { core in try core.removeFetchedFiles() }
    }

    /// Fetches the bytes of every file attached to an item the copy holds that the cache does not hold whole,
    /// smallest first, so they are there offline.
    ///
    /// Run it after a hydration and after a catch-up. It resumes the part of a file an earlier fetch left. It waits
    /// out a server that asks for a wait of a minute or less. It stops at the first file the disk has no room for,
    /// once the server cannot be reached, or once the server asks for a longer wait; a file that fails otherwise is
    /// passed over. The report, and `status().fileCache.attachments`, say what is still not held and why.
    ///
    /// Canceling the task stops it and throws `canceled`; the files it had fetched stay. Throws `readingHandle`
    /// for a reader and for a folder's copy, and `noServer` for a copy without a server.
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

    /// Sends what the queue holds once, and records each verdict.
    ///
    /// A held `changes()` stream also drains once when its server is back,
    /// and once after a drain left a write undelivered. A held `updates()`
    /// sequence also drains again, while the copy follows, after a drain
    /// left a write undelivered. Otherwise nothing drains on its own.
    public func drain() async throws -> DrainReport {
        try await drainQueue(holder, feed, reporting: lifecycle)
    }

    /// Queues a blocked or dead write to go again on the next drain.
    ///
    /// The write keeps the idempotency key it was queued under, unless it was blocked `keySpent`,
    /// `conflictUnresolved` or `ancestorUnavailable`, which go under a fresh one. A row write is released with every
    /// other write of its batch.
    public func release(_ id: String) async throws -> Bool {
        try await holder.run { core in try core.release(id: id) }
    }

    /// Releases the write only if it is still blocked for the given reason.
    ///
    /// Returns `false` if the write is missing or its verdict does not match. A match follows the same key and batch
    /// rules as ``release(_:)``.
    public func release(_ id: String, ifBlockedFor reason: BlockedReason) async throws -> Bool {
        try await holder.run { core in try core.releaseIfBlocked(id: id, reason: reason.core) }
    }

    public func release(reason: BlockedReason) async throws -> UInt64 {
        try await holder.run { core in try core.releaseReason(reason: reason.core) }
    }

    /// Takes a write that can never be sent out of the queue, and puts its
    /// row back to what the server holds.
    ///
    /// Only a dead write, or one blocked `keySpent`, `ancestorUnavailable`, `conflictUnresolved`, `failingAlone`,
    /// `instanceChanged`, `recordUnread` or `serverRestored`, is eligible. For any other verdict, the result is empty.
    /// Writes still waiting on it through ``QueuedWrite/dependsOn`` are refused unsent. Use ``discard(_:)`` once the
    /// person has recovered their content. If the server already holds the item a withdrawn create made, its
    /// dependents lose that dependency and keep their verdicts. A write that only follows the withdrawn write in
    /// ``QueuedWrite/follows`` keeps its place in the queue.
    ///
    /// Withdrawing a `keySpent` write avoids sending it again after the app has returned its content to the person.
    /// The copy needs the server to read the affected rows. If the copy changes during that read, the result is
    /// empty and the caller can retry. The result includes the ID of every write withdrawn, including the other
    /// writes in a table batch.
    public func withdraw(_ id: String) async throws -> [String] {
        let withdrawn = try await holder.run { core in try core.withdraw(id: id) }
        if !withdrawn.isEmpty {
            feed.announce(Change(origin: .refreshed(.withdrawn), itemId: nil, edgeId: nil))
        }
        return withdrawn
    }

    /// Clears answered writes, which otherwise stay in the queue with the
    /// server's answer.
    ///
    /// Blocked and dead writes stay until released or withdrawn, as does an
    /// answered write a waiting write depends on, and a refused write that
    /// carried content stays, its `body` readable, until `discard(_:)`.
    ///
    /// Tells every held stream `.refreshed(.forgotten)` when it cleared a
    /// write, and nothing when it cleared none.
    public func forgetAnswered() async throws -> UInt64 {
        let forgotten = try await holder.run { core in try core.forgetAnswered() }
        announceForgotten(forgotten > 0)
        return forgotten
    }

    /// Clears only the named answered writes, under the rules
    /// `forgetAnswered()` keeps, and returns how many went.
    ///
    /// Every other answered write stays, so an app clears just the answers it
    /// has read; a drain that ran since, such as the one a held `changes()`
    /// stream makes when its server is back, leaves its answers for the next
    /// read. An id that names no write, or a write with no answer yet, is
    /// ignored, and an empty list clears nothing. It tells every held stream
    /// `.refreshed(.forgotten)` when it cleared a write, and nothing when it
    /// cleared none.
    public func forgetAnswered(ids: [String]) async throws -> UInt64 {
        let forgotten = try await holder.run { core in try core.forgetAnsweredIds(ids: ids) }
        announceForgotten(forgotten > 0)
        return forgotten
    }

    /// Clears what `forgetAnswered()` clears and returns each write it took, as ``all()`` showed it, in one step.
    ///
    /// An app that acts on answers takes them with this, rather than reading the queue and then forgetting: two
    /// callers taking at once never both get one answer, and no answer is cleared without being returned. A refused
    /// write that carried content stays, its `body` readable, until `discard(_:)`.
    ///
    /// Tells every held stream `.refreshed(.forgotten)` when it took a write, and nothing when it took none.
    public func takeAnswered() async throws -> [QueuedWrite] {
        let taken = try await holder.run { core in try core.takeAnswered().map(QueuedWrite.init) }
        announceForgotten(!taken.isEmpty)
        return taken
    }

    /// Takes a refused write, and the content it carried, out of the queue.
    ///
    /// `false` for a write that is not refused, or that a waiting write
    /// still depends on, and `notFound` for an id the queue does not hold.
    /// A create refused onto a row its natural key names that no read has
    /// found is taken even with writes waiting on it, and they are refused
    /// unsent. A create's discard first waits for a drain already running to
    /// end. A row write is taken with every other write of its batch.
    /// The copy's row already shows what the server holds.
    ///
    /// Tells every held stream `.refreshed(.forgotten)` when it took the
    /// write, and nothing when it returns `false`.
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

/// Reads the type catalog again, then applies every event since the last hydration or catch-up, and tells every
/// held stream what changed.
///
/// `told` hears how the catch-up ended while the copy's turn is still held, so a call that waited for this one runs
/// after it has been told.
func caughtUp(
    _ holder: CoreHolder, _ feed: Feed, told: ((Result<CatchUpReport, any Error>) -> Void)? = nil
) async throws -> CatchUpReport {
    // The core commits a new catalog before it applies anything, so a
    // catch-up that then fails has still changed it, and says so.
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

/// Sends what the queue holds once, and tells every held stream what the drain answered.
///
/// It tells `lifecycle` how the drain ended.
///
/// The key the drain ran under is read once the core is leased, so a key change that completes while the drain waits
/// for room cannot give its result to the old key. The app's own drain refused before it had a lease says nothing to
/// `lifecycle`; a retry's refusal is judged by its `epoch`, so a retry refused while a key change is failing still
/// schedules the next one.
func drainQueue(_ holder: CoreHolder, _ feed: Feed, reporting lifecycle: Lifecycle, epoch: Int? = nil) async throws
    -> DrainReport
{
    let leasedKey = Mutex<Int?>(nil)
    let outcome: Result<DrainReport, any Error>
    do {
        outcome = .success(
            DrainReport(
                try await holder.runUntilCanceled { core, stop in
                    leasedKey.withLock { $0 = lifecycle.leasedKeyEpoch }
                    return try core.drain(stop: stop)
                }))
    } catch {
        outcome = .failure(error)
    }
    let key = leasedKey.withLock { $0 }
    switch outcome {
    case .success(let report):
        for change in report.changes() { feed.announce(change) }
        lifecycle.drained(report, epoch: epoch, keyEpoch: key)
        return report
    case .failure(let error):
        if key != nil || epoch != nil { lifecycle.drainFailed(error, epoch: epoch, keyEpoch: key) }
        throw error
    }
}

/// Queues one write and tells every held stream of it.
func queued(
    _ holder: CoreHolder, _ feed: Feed, _ work: @escaping @Sendable (any CoreProtocol) throws -> MarfaCore.QueuedWrite
)
    async throws -> QueuedWrite
{
    let written = try await holder.run { QueuedWrite(try work($0)) }
    feed.announce(written)
    return written
}

/// Runs blocking work that is not a call into the open core, such as a network request, a keychain read or opening
/// a store, on ``CoreQueue/blocking``.
///
/// It runs even for a canceled task, since what it does, such as releasing the
/// store or opening it, must not be left half done.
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
    /// The refusals `Core.replaceRefused` gives when another opener replaced the store between the two calls.
    fileprivate var isLostReplacementRace: Bool {
        switch self {
        case .ReadingHandle, .Invalid: true
        default: false
        }
    }
}
