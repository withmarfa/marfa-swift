#if os(macOS)
import Foundation
package import MarfaCore
import Synchronization

/// The folders on this Mac: directories whose files Marfa keeps in step with a folder's settings on the server.
///
/// Folders work through the same core and the same registry as the CLI, `marfa`, so a folder
/// added here appears in `marfa folders list`, and one added there appears in `list()`.
///
/// A new folder's first sync waits for the person to confirm it: `sync(_:)` reads the folder and returns
/// ``FolderSyncResult/awaitingConfirmation(_:)`` with what the sync will do, and nothing is written into the
/// directory or sent until `confirmFirstSync(in:)`. `remove(_:)` cancels it and leaves the files.
///
/// `pause(_:)` stops a directory's sync until `resume(_:)`: a watch skips it, and a call that would read the
/// server's side or write either side, such as `sync(_:)`, throws ``MarfaError/syncPaused(message:)``.
///
/// One process works a folder at a time. When `add(_:following:)`, `sync(_:)`, `trashHeld(in:paths:)`,
/// `keepHeld(in:paths:writeBack:)`, `forget(_:)`, `confirmFirstSync(in:)`,
/// `confirmRemoval(in:)`, `restoreRemoval(in:)`, `remove(_:)`, `pause(_:)` or `resume(_:)` finds the folder held
/// by a watch, whether this app's own or the command-line tool's, it asks the watch to let the folder go and
/// waits up to 10 seconds. A watch of this app lets it go at the end of the step of its pass under way, tells
/// ``FolderEvent/handedOver``, and takes the folder back once the call ends, telling ``FolderEvent/takenBack``;
/// while the sync is paused it tells ``FolderEvent/paused`` and holds nothing. If a watch keeps the folder past
/// that time, `forget(_:)` reports it in ``Forgotten/notChanged``; the other calls throw `MarfaError.readingHandle`.
/// `watch(_:)` throws `readingHandle` at once while another process holds the folder.
/// `status(of:)` still answers beside a watch.
/// Every call runs off the caller's thread.
///
/// A call sends the path of the `URL` it is given byte for byte, and a folder is found by exactly those bytes.
/// `URL(filePath:)` rewrites a precomposed name, such as `Café`, in decomposed form, so make a URL from a path string
/// with `URL(fileURLWithFileSystemRepresentation:isDirectory:relativeTo:)`. The URLs these calls answer keep their
/// bytes.
public struct Folders: FolderFileManaging {
    /// The server configuration for `add(_:following:)`, `sync(_:)`, `restoreRemoval(in:)`, `watch(_:)` and
    /// `keepHeld(in:paths:writeBack:)` with `writeBack: true`.
    ///
    /// Those calls need access to any configured credential. `pause(_:)` and `resume(_:)` use the configuration
    /// for best-effort health reports when the credential is available.
    public let server: Server?

    /// Creates a value that works the Mac's folders, reaching `server` where one is given.
    ///
    /// Without a server, only `list()`, `status(of:)`, `confirmFirstSync(in:)`, `confirmRemoval(in:)`,
    /// `restoreRemoval(in:)`, `remove(_:)`, `pause(_:)`, `resume(_:)`, the unmatched and kept file calls,
    /// `heldFiles(in:)`, `trashHeld(in:paths:)`, `keepHeld(in:paths:writeBack:)` with `writeBack: false`,
    /// `remembering(_:)` and `forget(_:)` work.
    public init(server: Server? = nil) {
        self.server = server
    }

    /// Makes a directory a folder that follows the settings of the `system.folder` item `folderId`, and lists
    /// it in the Mac's registry.
    ///
    /// The directory is made if it isn't there. Its first sync waits: `sync(_:)` says what it will do, and
    /// `confirmFirstSync(in:)` lets it go.
    ///
    /// A directory in iCloud Drive, in a cloud service's synced location or on a network file system is added
    /// all the same. The result's ``AddedFolder/storage`` says which, so the app can warn once.
    public func add(_ directory: URL, following folderId: String) async throws -> AddedFolder {
        let dir = directory.path(percentEncoded: false)
        return AddedFolder(try await run { folders in try folders.add(dir: dir, folder: folderId) })
    }

    /// The folders the Mac's registry lists, including those the command-line tool added.
    public func list() async throws -> [ListedFolder] {
        try await run(reaching: .never) { folders in try folders.list().map(ListedFolder.init) }
    }

    /// Where every file in the folder stands, read from the folder's own store without asking the server.
    public func status(of directory: URL) async throws -> FolderStatus {
        let dir = directory.path(percentEncoded: false)
        return FolderStatus(try await run(reaching: .never) { folders in try folders.status(dir: dir) })
    }

    /// Removes the named files that are still unmatched and unchanged, leaving their items in Marfa.
    ///
    /// Ask the person before removing them. Each path is relative to the folder. A file that cannot safely go is
    /// returned with its reason. The next sync sends the placement changes.
    public func removeUnmatched(in directory: URL, paths: [String]) async throws -> UnmatchedRemoved {
        try await run(reaching: .never) { folders in
            UnmatchedRemoved(try folders.removeUnmatched(dir: directory.path(percentEncoded: false), paths: paths))
        }
    }

    /// Reads the files Marfa set aside, in path order, even while a watch holds the folder.
    public func keptFiles(in directory: URL) async throws -> [KeptFile] {
        try await run(reaching: .never) { folders in
            try folders.kept(dir: directory.path(percentEncoded: false)).map(KeptFile.init)
        }
    }

    /// Discards unchanged kept files and puts back those a program wrote to.
    ///
    /// Ask the person before discarding. Like `removeUnmatched(in:paths:)`, this waits up to ten seconds for a
    /// watch to release the folder, then throws `MarfaError.readingHandle` if the watch still holds it.
    public func discardKept(in directory: URL) async throws -> KeptDiscarded {
        try await run(reaching: .never) { folders in
            KeptDiscarded(try folders.discardKept(dir: directory.path(percentEncoded: false)))
        }
    }

    /// The files whose delete the folder holds, in path order, each with why.
    ///
    /// A folder with no holds answers an empty list. Asks no watch for the folder, and needs no server or sign-in.
    public func heldFiles(in directory: URL) async throws -> [HeldFile] {
        try await run(reaching: .never) { folders in
            try folders.held(dir: directory.path(percentEncoded: false)).map(HeldFile.init)
        }
    }

    /// Queues the delete of each named held file's item, checked against the item's version.
    ///
    /// Show the person each file first. Each path is relative to the folder. The delete is sent at the next sync.
    /// A file found in another folder as a move comes back in ``SettledHeld/moved`` and its item stays. A path the
    /// call can't settle comes back in ``SettledHeld/notSettled`` with why. This needs no server or sign-in, so a
    /// locked keychain doesn't stop it. It waits up to 10 seconds for a watch to release the folder, and throws
    /// ``MarfaError/syncPaused(message:)`` while paused.
    public func trashHeld(in directory: URL, paths: [String]) async throws -> SettledHeld {
        try await run(reaching: .never) { folders in
            SettledHeld(try folders.trashHeld(dir: directory.path(percentEncoded: false), paths: paths))
        }
    }

    /// Keeps each named held file's item and lets the folder's file of it go.
    ///
    /// With `writeBack`, writes the file again where the folder's query holds the item. A settled file the call
    /// can't write comes back in ``SettledHeld/notWrittenBack`` with why. A path the call can't settle, such as
    /// one occupied by another item's file that write-back would replace, comes back in ``SettledHeld/notSettled``.
    /// Without `writeBack` this needs no server or sign-in, so a locked keychain doesn't stop it; with it, the pull
    /// reads the sign-in. It waits up to 10 seconds for a watch to release the folder, and throws
    /// ``MarfaError/syncPaused(message:)`` while paused.
    public func keepHeld(in directory: URL, paths: [String], writeBack: Bool = false) async throws -> SettledHeld {
        try await run(reaching: writeBack ? .server : .never) { folders in
            SettledHeld(
                try folders.keepHeld(dir: directory.path(percentEncoded: false), paths: paths, writeBack: writeBack))
        }
    }

    /// Which folders on this Mac remember a directory, such as one the registry no longer lists, and what
    /// forgetting it would release or keep held.
    ///
    /// Show the person each folder and held file before ``forget(_:)``: a held file whose
    /// ``WaitingHeldFile/stillWaitsOn`` is empty is decided again at its folder's next sync once the directory is
    /// forgotten, which can send its item to the bin. The directory is matched exactly as a folder records it,
    /// made absolute without following symbolic links. Unless the registry lists the directory, this throws
    /// `MarfaError.invalid` if the path exists and is anything other than a readable empty directory. The check
    /// ignores system names such as `.DS_Store`. The preview names unreadable folders in ``Remembered/notRead``.
    ///
    /// This only reads, asks no watch for a folder, and needs no server or sign-in.
    public func remembering(_ directory: URL) async throws -> Remembered {
        let dir = directory.path(percentEncoded: false)
        return Remembered(try await run(reaching: .never) { folders in try folders.remembering(dir: dir) })
    }

    /// Forgets a directory in each folder `remembered` names, once the person confirms it is gone for good.
    ///
    /// Pass the value ``remembering(_:)`` returned, unchanged. A hold can change if it still records the directory
    /// and the same item has stayed missing since the time shown. A hold shown as releasable is released if it still
    /// waits on this directory alone, and its folder's next sync decides it again. A hold that now waits on other
    /// directories stays held on those. If the preview showed other directories and none remain, the hold still
    /// waits on this directory and the result names it in ``ForgottenIn/notReleased``.
    /// The call leaves the registry and the bin untouched.
    ///
    /// A folder is left as it was, and named in ``Forgotten/notChanged`` with why, when another process doesn't let
    /// it go, its store is no longer the one shown, the directory has since become occupied, or the registry listed
    /// the directory when it was shown or lists it now. Where the registry lists it now, ``Forgotten/listed`` is
    /// `true`: remove it first, then call ``remembering(_:)`` again. If the path is occupied when the call starts
    /// and the registry doesn't list it, this throws `MarfaError.invalid`, with the same occupancy check as
    /// ``remembering(_:)``.
    ///
    /// This needs no server or sign-in, so a locked keychain doesn't stop it. It waits up to 10 seconds for a watch
    /// to release each folder.
    public func forget(_ remembered: Remembered) async throws -> Forgotten {
        let shown = remembered.core
        return Forgotten(try await run(reaching: .never) { folders in try folders.forgetRemembered(remembered: shown) })
    }

    /// Pauses the directory's sync until ``resume(_:)``.
    ///
    /// A watch skips the folder, and `sync(_:)`, `confirmFirstSync(in:)`, `confirmRemoval(in:)`,
    /// `restoreRemoval(in:)`, `trashHeld(in:paths:)` and `keepHeld(in:paths:writeBack:)` throw
    /// ``MarfaError/syncPaused(message:)``. Sync leaves the folder's files as they are while paused.
    /// Returns whether the sync was running.
    ///
    /// When the pause changes, the folder can send a best-effort health report to the server.
    @discardableResult
    public func pause(_ directory: URL) async throws -> Bool {
        let dir = directory.path(percentEncoded: false)
        return try await run(reaching: .whenSignedIn) { folders in try folders.pause(dir: dir) }
    }

    /// Lets a paused directory's sync go on.
    ///
    /// Returns whether it was paused. When the pause ends, the folder can send a best-effort health report to
    /// the server.
    @discardableResult
    public func resume(_ directory: URL) async throws -> Bool {
        let dir = directory.path(percentEncoded: false)
        return try await run(reaching: .whenSignedIn) { folders in try folders.resume(dir: dir) }
    }

    /// Syncs the folder once: sends what changed on disk, catches up with the server, writes out what the
    /// folder's query matches, and sends the placements of the files it wrote.
    ///
    /// While the folder's first sync waits to be confirmed, it only reads the folder and returns
    /// ``FolderSyncResult/awaitingConfirmation(_:)``: nothing was written or sent.
    ///
    /// When the server can't be reached, the sync still writes out the copy it holds, and `catchUpError` says
    /// why it couldn't catch up.
    public func sync(_ directory: URL) async throws -> FolderSyncResult {
        let dir = directory.path(percentEncoded: false)
        return FolderSyncResult(try await run { folders in try folders.sync(dir: dir) })
    }

    /// Lets the folder's first sync go.
    ///
    /// The next `sync(_:)` or `watch(_:)` runs it. Returns whether it was waiting. Asks nothing of the server.
    @discardableResult
    public func confirmFirstSync(in directory: URL) async throws -> Bool {
        let dir = directory.path(percentEncoded: false)
        return try await run(reaching: .never) { folders in try folders.confirmFirstSync(dir: dir) }
    }

    /// Lets a paused large removal and a paused drop of new files go: deletes are queued for the next sync, files
    /// whose items left elsewhere are removed, and the held new files are queued as items.
    public func confirmRemoval(in directory: URL) async throws -> ConfirmedFolder {
        let dir = directory.path(percentEncoded: false)
        return ConfirmedFolder(try await run(reaching: .never) { folders in try folders.confirm(dir: dir) })
    }

    /// Cancels a paused large removal: files gone from the disk are written back, and items that left elsewhere
    /// are restored at the next sync.
    public func restoreRemoval(in directory: URL) async throws -> RestoredRemoval {
        let dir = directory.path(percentEncoded: false)
        return RestoredRemoval(try await run { folders in try folders.restore(dir: dir) })
    }

    /// Takes the folder off this Mac, and leaves its files as plain files.
    ///
    /// On a folder whose first sync waits, it cancels that sync.
    ///
    /// Throws `MarfaError.invalid` while writes wait to be sent; sync first, except where another Marfa instance
    /// answers at the folder's server, or the server cannot be asked after another instance answered there. None of
    /// those writes can reach such a server, so the folder is removed and the answer names each file that holds a
    /// change the folder could not send (``FolderRemoval/files``). A folder whose directory is gone is only taken
    /// off the registry. It also throws `invalid` for a path that passes through a symbolic link, unless it is the
    /// path the registry lists, which `list()` gives and the error names.
    ///
    /// Show the person every file in the answer: a deleted file and a moved one are in no file of the folder. The
    /// changes to changed, new and moved files stay in the directory. The answer names only what the folder could
    /// not send, so also ask the person to check any other file that differs from that instance's copy.
    ///
    /// This reads no sign-in, so a locked keychain doesn't stop it. Where the folder recorded that another instance
    /// answered at its server, it asks that server, with no credential, which instance answers there now.
    public func remove(_ directory: URL) async throws -> FolderRemoval {
        let dir = directory.path(percentEncoded: false)
        return FolderRemoval(try await run(reaching: .never) { folders in try folders.remove(dir: dir) })
    }

    /// Starts keeping the folder in step while the app runs, as `marfa folders watch` does.
    ///
    /// Throws at once when the folder can't be opened, such as when another process holds it, and throws
    /// `MarfaError.firstSyncWaiting` while the folder's first sync waits to be confirmed, and
    /// ``MarfaError/syncPaused(message:)`` while its sync is paused. Once started, the
    /// watch holds the folder until it ends, except while it lets the folder go to a call of ``Folders`` or a
    /// command that asks for it: the watch tells ``FolderEvent/handedOver`` then, and ``FolderEvent/takenBack``
    /// once it has the folder again.
    public func watch(_ directory: URL) async throws -> FolderWatch {
        let dir = directory.path(percentEncoded: false)
        let (events, continuation) = AsyncThrowingStream<FolderEvent, any Error>.makeStream()
        let ending = FolderWatch.Ending()
        let relay = FolderRelay(continuation: continuation, ending: ending)
        let subscription = try await run { folders in try folders.watch(dir: dir, listener: relay) }
        continuation.onTermination = { [weak subscription] _ in subscription?.stop() }
        return FolderWatch(events: events, subscription: subscription, ending: ending)
    }

    private func run<T: Sendable>(
        reaching: Reaching = .server, _ work: @escaping @Sendable (MarfaCore.Folders) throws -> T
    ) async throws -> T {
        let server = reaching == .never ? nil : server
        return try await background {
            var reached = server
            var key: String?
            do {
                key = try server?.openingToken()
            } catch is Keychain.Failure where reaching == .whenSignedIn {
                reached = nil
            } catch SignInError.notSignedIn where reaching == .whenSignedIn {
                reached = nil
            }
            return try work(
                MarfaCore.Folders(
                    url: reached?.url.absoluteString, key: key, renewer: reached?.credential.map(TokenRenewer.init)))
        }
    }

    /// When a call gets the configured server.
    private enum Reaching {
        case server
        case never
        /// A failed health report does not stop the local pause or resume.
        case whenSignedIn
    }
}

/// A folder kept in step while the app runs.
///
/// Iterate it for what the watch does. The sequence ends without an error after `stop()`,
/// ``FolderEvent/removed`` or ``FolderEvent/unlisted``. It throws a `MarfaError` when the watch fails:
/// when the server refuses the credential (`unauthorized`), when the server's changes stop
/// reaching the folder, or when the directory can't be watched. Cancelling the task that iterates it stops
/// the watch, and so does releasing it while nothing iterates it; leaving a loop over it early doesn't, so
/// call `stop()`.
public final class FolderWatch: AsyncSequence, Sendable {
    public typealias Element = FolderEvent

    private let events: AsyncThrowingStream<FolderEvent, any Error>
    private let subscription: MarfaCore.Subscription
    private let ending: Ending

    fileprivate init(
        events: AsyncThrowingStream<FolderEvent, any Error>, subscription: MarfaCore.Subscription, ending: Ending
    ) {
        self.events = events
        self.subscription = subscription
        self.ending = ending
    }

    /// Stops the watch, and returns once it has let go of the folder.
    ///
    /// A pass under way finishes first.
    public func stop() async {
        subscription.stop()
        await ending.wait()
    }

    public func makeAsyncIterator() -> Iterator {
        Iterator(events: events.makeAsyncIterator(), watch: self)
    }

    public struct Iterator: AsyncIteratorProtocol {
        var events: AsyncThrowingStream<FolderEvent, any Error>.AsyncIterator
        // Keeps the watch running for as long as it is iterated.
        let watch: FolderWatch

        public mutating func next() async throws -> FolderEvent? {
            try await events.next()
        }
    }

    final class Ending: Sendable {
        private struct State {
            var ended = false
            var waiting: [CheckedContinuation<Void, Never>] = []
        }

        private let state = Mutex(State())

        func end() {
            let waiting = state.withLock { state -> [CheckedContinuation<Void, Never>] in
                state.ended = true
                defer { state.waiting = [] }
                return state.waiting
            }
            for continuation in waiting { continuation.resume() }
        }

        func wait() async {
            await withCheckedContinuation { continuation in
                let ended = state.withLock { state -> Bool in
                    if !state.ended { state.waiting.append(continuation) }
                    return state.ended
                }
                if ended { continuation.resume() }
            }
        }
    }
}

/// The core calls it on a thread of its own, and holds it until `ended` returns.
private final class FolderRelay: MarfaCore.FolderListener, Sendable {
    let continuation: AsyncThrowingStream<FolderEvent, any Error>.Continuation
    let ending: FolderWatch.Ending

    init(continuation: AsyncThrowingStream<FolderEvent, any Error>.Continuation, ending: FolderWatch.Ending) {
        self.continuation = continuation
        self.ending = ending
    }

    func told(event: MarfaCore.FolderEvent) {
        continuation.yield(FolderEvent(event))
    }

    func ended(error: MarfaCore.MarfaError?) {
        if let error {
            continuation.finish(throwing: MarfaError(error))
        } else {
            continuation.finish()
        }
        ending.end()
    }
}

/// What a watch does, each when it happens.
public enum FolderEvent: Sendable, Hashable {
    /// The watch is watching the directory, and its passes begin. `storage` says why the directory is in
    /// cloud-synced or network storage, where it is; the watch works all the same.
    case watching(URL, storage: StorageCause?)
    /// The file system reported an error; the watch goes on.
    case watcherFailed(message: String)
    /// Hydrating the folder failed, and the watch tries again after the wait. Reported once for each run of
    /// failures.
    case retrying(MarfaError, after: Duration)
    /// The server can't be reached, and writes wait. Reported when it changes.
    case unreachable(reason: String)
    /// The server answers again. Reported when it changes.
    case reachable
    /// The folder's directory is gone, and the watch waits for it to come back. Reported once.
    case waiting(reason: String)
    /// A pass that changed something, or found something new to report.
    case passed(FolderPass)
    /// A call of ``Folders`` or a command asked for the folder, and the watch let it go at the end of the step
    /// of its pass under way. The watch waits, and takes the folder back once the folder is free: `takenBack`
    /// says so. Passes don't run in between, so a folder shown as in step isn't while this stands.
    case handedOver
    /// The watch let the folder go, and another process holds it past the time a caller waits, with no call
    /// asking for it. Reported once. The watch takes the folder back once that process lets it go.
    case heldElsewhere
    /// The directory's sync was paused with ``Folders/pause(_:)``, and the watch let the folder go and waits,
    /// holding nothing, for ``Folders/resume(_:)``. Reported once for each pause. The watch takes the folder back
    /// once the pause ends: `takenBack` says so.
    case paused
    /// The watch took the folder back and keeps it in step again. It follows `handedOver`, `heldElsewhere` or
    /// `paused`, and stands in for a second `watching`.
    case takenBack
    /// The call the folder was let go to removed the folder from this Mac, so there is nothing to watch. The
    /// watch ends without an error.
    case removed
    /// The call the folder was let go to took the folder off the Mac's registry and left its state. The watch
    /// ends without an error, and the folder stays off the registry.
    case unlisted

    init(_ core: MarfaCore.FolderEvent) {
        switch core {
        case .watching(let dir, let storage):
            self = .watching(folderPath(dir), storage: storage.map(StorageCause.init))
        case .watcherFailed(let message): self = .watcherFailed(message: message)
        case .retrying(let error, let waitMs): self = .retrying(MarfaError(error), after: .milliseconds(waitMs))
        case .unreachable(let reason): self = .unreachable(reason: reason)
        case .reachable: self = .reachable
        case .waiting(let reason): self = .waiting(reason: reason)
        case .passed(let pass): self = .passed(FolderPass(pass))
        case .handedOver: self = .handedOver
        case .heldElsewhere: self = .heldElsewhere
        case .paused: self = .paused
        case .takenBack: self = .takenBack
        case .removed: self = .removed
        case .unlisted: self = .unlisted
        }
    }
}

/// A folder as the Mac's registry lists it.
public struct ListedFolder: Sendable, Hashable {
    /// The directory, with symbolic links resolved as far as it exists.
    public var directory: URL
    /// The id of the `system.folder` item whose settings the folder follows.
    public var folderId: String
    /// The directory's sync is paused with ``Folders/pause(_:)``.
    public var syncPaused: Bool

    /// The opaque ID this copy reports in server folder status, when the registry has one.
    public var storeId: String?

    public init(directory: URL, folderId: String, syncPaused: Bool = false, storeId: String? = nil) {
        self.directory = directory
        self.folderId = folderId
        self.syncPaused = syncPaused
        self.storeId = storeId
    }

    init(_ core: MarfaCore.ListedFolder) {
        self.init(
            directory: folderPath(core.dir), folderId: core.folder,
            syncPaused: core.paused, storeId: core.store)
    }
}

/// A folder `add(_:following:)` made.
public struct AddedFolder: Sendable, Hashable {
    /// The directory, with symbolic links resolved as far as it exists.
    public var directory: URL
    /// The id of the `system.folder` item whose settings the folder follows.
    public var folderId: String
    /// Why the directory is in cloud-synced or network storage, where it is.
    ///
    /// The folder works all the same.
    public var storage: StorageCause?
    /// Whether Git tracks files in the directory, or `false` when Git could not answer.
    public var gitTracked: Bool

    public init(directory: URL, folderId: String, storage: StorageCause? = nil, gitTracked: Bool = false) {
        self.directory = directory
        self.folderId = folderId
        self.storage = storage
        self.gitTracked = gitTracked
    }

    init(_ core: MarfaCore.AddedFolder) {
        self.init(
            directory: folderPath(core.dir), folderId: core.folder,
            storage: core.storage.map(StorageCause.init), gitTracked: core.gitTracked)
    }
}

/// What ``Folders/remove(_:)`` did.
public struct FolderRemoval: Sendable, Hashable {
    /// The directory, with symbolic links resolved as far as it exists.
    public let directory: URL
    /// Whether the folder's state went.
    ///
    /// Where it is `false`, only the folder's entry on the registry did, and ``reason`` says why nothing was
    /// deleted.
    public let removed: Bool
    /// Why nothing was deleted, where ``removed`` is `false`.
    public let reason: String?
    /// The id of the `system.folder` item the folder followed, where its state went: what
    /// ``Folders/add(_:following:)`` takes to follow that folder again.
    public let folderId: String?
    /// How many writes waited unsent.
    ///
    /// It counts them when another Marfa instance answers at the folder's server, and is 0 otherwise.
    public let unsent: UInt64
    /// The files that hold changes the folder could not send.
    ///
    /// It is empty where ``unsent`` is 0. An empty list does not show that no other file differs from that
    /// instance's copy.
    public let files: [UnsentFile]

    init(_ core: MarfaCore.FolderRemoval) {
        directory = folderPath(core.dir)
        removed = core.removed
        reason = core.reason
        folderId = core.folder
        unsent = core.unsent
        files = core.files.map(UnsentFile.init)
    }
}

/// A file whose change the folder's server never received.
public struct UnsentFile: Sendable, Hashable {
    /// How the file differs from what the server last received.
    public let change: UnsentChange
    /// Its path in the directory.
    ///
    /// It is `nil` for a deleted file whose path the copy holds no record of.
    public let path: String?
    /// Where a moved file was before it moved.
    public let from: String?
    /// The id of its item, where it has one.
    public let itemId: String?

    init(_ core: MarfaCore.UnsentFile) {
        change = UnsentChange(core.change)
        path = core.path
        from = core.from
        itemId = core.item
    }
}

/// How a file differs from what the folder's server last received.
public enum UnsentChange: Sendable, Hashable {
    /// Its changes stay in the file.
    case changed
    /// The server never received the file, and it stays in the directory.
    case new
    /// The file moved from ``UnsentFile/from``, which no file records.
    case moved
    /// The file is gone from the directory, which no file records.
    case deleted

    init(_ core: MarfaCore.UnsentChange) {
        switch core {
        case .changed: self = .changed
        case .new: self = .new
        case .moved: self = .moved
        case .deleted: self = .deleted
        }
    }
}

/// Why a folder's directory is in cloud-synced or network storage, where a second program may sync the same
/// files or changes may not be noticed.
///
/// It is a warning, not a refusal: the folder works. Show ``warning`` once for each folder in a session.
public enum StorageCause: Sendable, Hashable {
    /// iCloud Drive syncs the files.
    case iCloudDrive
    /// A cloud service syncs the files.
    case cloudService
    /// macOS reports the directory as synced by iCloud Drive or by another cloud service, and doesn't say which.
    case cloudSynced
    /// A network file system holds the files, named as macOS names it, such as `smbfs` or `nfs`. Changes made
    /// from another computer may not be noticed.
    case networkFileSystem(kind: String)

    /// Where the folder is, to finish a sentence such as "This folder is in …".
    public var location: String {
        switch self {
        case .iCloudDrive: "iCloud Drive"
        case .cloudService: "a cloud service"
        case .cloudSynced: "iCloud Drive or another cloud service"
        case .networkFileSystem(let kind): "a network file system (\(kind))"
        }
    }

    /// A plain warning that names the cause.
    public var warning: String {
        switch self {
        case .iCloudDrive, .cloudService, .cloudSynced:
            "This folder is in \(location). Marfa and the service both sync its files, which can cause clashes."
        case .networkFileSystem:
            "This folder is on \(location). Changes made from another computer may not be noticed."
        }
    }

    init(_ core: MarfaCore.StorageCause) {
        switch core {
        case .iCloudDrive: self = .iCloudDrive
        case .cloudService: self = .cloudService
        case .cloudSynced: self = .cloudSynced
        case .networkFileSystem(let kind): self = .networkFileSystem(kind: kind)
        }
    }
}

/// Where every file in a folder stands.
public struct FolderStatus: Sendable, Hashable {
    /// The directories the folder flagged, each with the reason.
    public var directories: [FlaggedFile]
    public var files: [FileStatus]
    /// A large removal or a large drop of new files waiting for `confirmRemoval(in:)`; a removal can also wait for
    /// `restoreRemoval(in:)`.
    public var paused: FolderPaused
    /// Set while the folder's first sync waits for `confirmFirstSync(in:)`.
    public var firstSync: WaitingFirstSync?
    /// The directory's sync is paused with ``Folders/pause(_:)``, which is not the `paused` removal above.
    public var syncPaused: Bool
    /// How many directories a watch last found it could not watch, from the folder's last health report.
    public var unwatched: UInt64

    public init(
        files: [FileStatus], directories: [FlaggedFile] = [], paused: FolderPaused = FolderPaused(),
        firstSync: WaitingFirstSync? = nil, syncPaused: Bool = false, unwatched: UInt64 = 0
    ) {
        self.directories = directories
        self.files = files
        self.paused = paused
        self.firstSync = firstSync
        self.syncPaused = syncPaused
        self.unwatched = unwatched
    }

    init(_ core: MarfaCore.FolderStatus) {
        self.init(
            files: core.files.map(FileStatus.init), directories: core.directories.map(FlaggedFile.init),
            paused: FolderPaused(core.paused), firstSync: core.firstSync.map(WaitingFirstSync.init),
            syncPaused: core.syncPaused, unwatched: core.unwatched)
    }
}

public struct FileStatus: Sendable, Hashable {
    /// The file's path inside the folder.
    public var path: String
    public var itemId: String?
    public var state: FileState
    /// For a waiting file, the kinds of write that wait, such as `create` or `edit`.
    public var waits: [String]
    public var flag: String?
    /// Why the file is held or waits.
    public var reason: String?
    public var warning: String?

    public enum Hold: String, Sendable {
        case removing
        case unsure
    }

    /// The reported removal hold, with its explanation in `reason`.
    public var hold: Hold? {
        state == .held ? flag.flatMap(Hold.init(rawValue:)) : nil
    }

    public init(
        path: String, itemId: String? = nil, state: FileState, waits: [String] = [], flag: String? = nil,
        reason: String? = nil, warning: String? = nil
    ) {
        self.path = path
        self.itemId = itemId
        self.state = state
        self.waits = waits
        self.flag = flag
        self.reason = reason
        self.warning = warning
    }

    init(_ core: MarfaCore.FileStatus) {
        self.init(
            path: core.path, itemId: core.itemId, state: FileState(core.state), waits: core.waits, flag: core.flag,
            reason: core.reason, warning: core.warning)
    }
}

public enum FileState: Sendable, Hashable {
    /// The file and its item agree.
    case inStep
    /// A write for the file waits to be sent.
    case waiting
    /// The file isn't sent; its status says why.
    case held
    /// The file's item no longer matches the folder's query.
    case unmatched
    /// The scan didn't reach the file, so it's held rather than deleted.
    case unreached
    /// The file lies where the folder doesn't take files.
    case outside

    init(_ core: MarfaCore.FileState) {
        switch core {
        case .inStep: self = .inStep
        case .waiting: self = .waiting
        case .held: self = .held
        case .unmatched: self = .unmatched
        case .unreached: self = .unreached
        case .outside: self = .outside
        }
    }
}

/// A large removal, or a large drop of new files, that waits for the person to confirm it; a removal can also be
/// cancelled.
public struct FolderPaused: Sendable, Hashable {
    /// Files gone from the disk whose deletes aren't sent.
    public var disk: UInt64
    /// Files left in place whose items left the folder's query elsewhere.
    public var pull: UInt64
    /// New files held back for being more than the folder's addition threshold lets in at once; confirming sends
    /// them.
    public var additions: UInt64
    /// New files left on the disk because the query would not hold them and the folder's ``OutsideQuery`` is `hold`.
    ///
    /// Confirming does not release them, so they don't count toward ``isPaused``.
    public var outsideQuery: UInt64

    /// Whether a removal or a drop of new files waits for confirmation.
    public var isPaused: Bool { disk + pull + additions > 0 }

    public init(disk: UInt64 = 0, pull: UInt64 = 0, additions: UInt64 = 0, outsideQuery: UInt64 = 0) {
        self.disk = disk
        self.pull = pull
        self.additions = additions
        self.outsideQuery = outsideQuery
    }

    init(_ core: MarfaCore.FolderPaused) {
        self.init(
            disk: core.disk, pull: core.pull, additions: core.additions, outsideQuery: core.outsideQuery)
    }
}

/// What a sync came to.
public enum FolderSyncResult: Sendable, Hashable {
    /// The sync ran.
    case synced(FolderSync)
    /// The folder's first sync waits for `confirmFirstSync(in:)`, so nothing was written or sent.
    case awaitingConfirmation(FirstSyncPlan)

    init(_ core: MarfaCore.FolderSyncOutcome) {
        switch core {
        case .done(let sync): self = .synced(FolderSync(sync))
        case .waiting(let plan): self = .awaitingConfirmation(FirstSyncPlan(plan))
        }
    }
}

/// What a folder's first sync will do, read from the folder as it stands.
public struct FirstSyncPlan: Sendable, Hashable {
    /// Files it will write into the directory, not counting those `left` counts.
    public let write: UInt64
    /// Files in the directory it will send, as new items or as the edits of the items they name.
    public let send: UInt64
    /// How many of the files it will write take a path a file it sends already has.
    ///
    /// Both end up in the folder, one of the two with a number in its name, and none is written over.
    public let beside: UInt64
    /// Items whose file it will not write, because a file it does not send is at that path.
    ///
    /// That file is one it holds back, such as one it cannot read, or one it takes no part in. The file stays
    /// as it is, and no file with a number in its name is written beside it.
    public let left: UInt64

    public init(write: UInt64, send: UInt64, beside: UInt64, left: UInt64) {
        self.write = write
        self.send = send
        self.beside = beside
        self.left = left
    }

    init(_ core: MarfaCore.FirstSyncPlan) {
        write = core.write
        send = core.send
        beside = core.beside
        left = core.left
    }
}

/// A first sync that waits for the person's go-ahead.
public struct WaitingFirstSync: Sendable, Hashable {
    /// What the last read of the folder said it will do, and `nil` until `sync(_:)` has read it.
    public let plan: FirstSyncPlan?

    public init(plan: FirstSyncPlan? = nil) {
        self.plan = plan
    }

    init(_ core: MarfaCore.WaitingFirstSync) {
        plan = core.plan.map(FirstSyncPlan.init)
    }
}

/// What one sync did.
public struct FolderSync: Sendable, Hashable {
    /// The hydration the sync ran first, where the folder's copy didn't hold what its settings ask for.
    public let hydrated: HydrateReport?
    /// Why the sync couldn't catch up with the server, where it couldn't.
    public let catchUpError: MarfaError?
    public let pass: FolderPass

    init(_ core: MarfaCore.FolderSync) {
        hydrated = core.hydrated.map(HydrateReport.init)
        catchUpError = core.catchUpError.map(MarfaError.init)
        pass = FolderPass(core.pass)
    }
}

/// One pass over a folder: the settings file's edit, the scan, the drain and the pull.
public struct FolderPass: Sendable, Hashable {
    public let settings: SettingsFileOutcome
    public let scan: FolderScan
    /// The writes the pass sent.
    ///
    /// A sync drains again after its pull, so this also counts the placements of the files the pull wrote; where
    /// the first drain or the catch-up showed the server can't take writes, it doesn't, and those placements wait
    /// for the next sync.
    ///
    /// A conflicted edit is a verdict of `.conflicted` naming the item and the copy that took its text. The drain
    /// answers every write the folder's store holds, so a verdict can be for an item that isn't a file of this
    /// folder.
    public let drain: DrainReport
    /// Edits written from a version the server no longer holds, sent again on the version the copy holds.
    public let rebased: UInt64
    /// Placements another Mac made first, followed instead.
    public let gaveWay: UInt64
    /// `nil` where the copy expired and couldn't be hydrated, so there was nothing to write out.
    public let pull: FolderPull?
    /// The files the scan and the pull held, each with why and each once.
    ///
    /// The pull's entries name their item.
    public let flagged: [FlaggedFile]

    init(_ core: MarfaCore.FolderPass) {
        settings = SettingsFileOutcome(core.settings)
        scan = FolderScan(core.scan)
        drain = DrainReport(core.drain)
        rebased = core.rebased
        gaveWay = core.gaveWay
        pull = core.pull.map(FolderPull.init)
        flagged = core.flagged.map(FlaggedFile.init)
    }
}

/// What became of the folder's settings file in a pass.
public struct SettingsFileOutcome: Sendable, Hashable {
    /// The file's edit went to the server.
    public let sent: Bool
    /// The file was written from the settings in force.
    public let written: Bool
    /// Why the file's edit isn't in force.
    public let flagged: String?
    /// Why the file couldn't be written; the next pass writes it.
    public let unwritten: String?

    init(_ core: MarfaCore.SettingsFileOutcome) {
        sent = core.sent
        written = core.written
        flagged = core.flagged
        unwritten = core.unwritten
    }
}

/// What a pass read from the disk.
public struct FolderScan: Sendable, Hashable {
    public let created: UInt64
    public let updated: UInt64
    public let renamed: UInt64
    /// Files whose bytes are as they were and have no write waiting.
    public let unchanged: UInt64
    /// Files whose bytes are as they were but whose create or edit the server hasn't answered yet.
    ///
    /// Not counted in `unchanged`.
    public let waiting: UInt64
    public let missing: UInt64
    public let deleted: UInt64
    public let skipped: UInt64
    /// Files moved to another folder on this Mac, so nothing was deleted.
    public let movedAway: UInt64
    /// Deletes a large removal holds back.
    public let paused: UInt64
    /// New files a large drop holds back, so they are not sent.
    public let pausedAdditions: UInt64
    /// New files left on the disk because the query would not hold them.
    public let heldOutside: UInt64
    /// Files found in no folder on this Mac, whose items were moved to the bin.
    public let trashed: [String]
    /// Files not sent because their names are ones that secrets use.
    public let secrets: [String]
    public let warnings: [FlaggedFile]
    /// Why the scan read nothing, where the folder's directory is gone.
    public let rootGone: String?
    /// Why the server refused a title lookup as a whole, where it did, so links by name waited.
    ///
    /// Said once for the pass.
    public let lookupRefused: String?

    init(_ core: MarfaCore.FolderScan) {
        created = core.created
        updated = core.updated
        renamed = core.renamed
        unchanged = core.unchanged
        waiting = core.waiting
        missing = core.missing
        deleted = core.deleted
        skipped = core.skipped
        movedAway = core.movedAway
        paused = core.paused
        pausedAdditions = core.pausedAdditions
        heldOutside = core.heldOutside
        trashed = core.trashed
        secrets = core.secrets
        warnings = core.warnings.map(FlaggedFile.init)
        rootGone = core.rootGone
        lookupRefused = core.lookupRefused
    }
}

/// What a pass wrote to the disk.
public struct FolderPull: Sendable, Hashable {
    public let written: UInt64
    public let rewritten: UInt64
    public let moved: UInt64
    public let unchanged: UInt64
    public let skipped: UInt64
    /// Files of items moved to the bin, purged, or moved out of the query's states, removed.
    public let removed: UInt64
    /// Of `removed`, the files of items purged, which no restore brings back.
    public let purged: UInt64
    /// Files of items gone from the query, kept because the person changed them.
    public let kept: UInt64
    /// Files the folder didn't write, and won't write over.
    public let unwritten: UInt64
    /// Files left because a program holds them open for writing, which a later pass writes or removes once the
    /// program closes them.
    public let busy: UInt64
    /// Items whose bytes couldn't be fetched.
    public let absent: UInt64
    /// Placements the server refused.
    public let unplaced: UInt64
    /// Files left in place whose items the query no longer matches.
    public let unmatched: UInt64
    /// Files a large removal holds back.
    public let paused: UInt64
    /// Why the pull wrote nothing, where the folder's directory is gone.
    public let rootGone: String?

    init(_ core: MarfaCore.FolderPull) {
        written = core.written
        rewritten = core.rewritten
        moved = core.moved
        unchanged = core.unchanged
        skipped = core.skipped
        removed = core.removed
        purged = core.purged
        kept = core.kept
        unwritten = core.unwritten
        busy = core.busy
        absent = core.absent
        unplaced = core.unplaced
        unmatched = core.unmatched
        paused = core.paused
        rootGone = core.rootGone
    }
}

/// A file a pass held or warned about.
public struct FlaggedFile: Sendable, Hashable {
    public let path: String
    public let flag: String
    public let reason: String
    /// The ID of the item whose file could not be written, where known.
    ///
    /// A pull sets this for `unwritten`, `outside`, `unsuited` or `absent`. Then `path` names where the pull
    /// would have written the file or where it left the item's file. A held-file write-back also sets this for
    /// `outside_query`. A file the scan flagged has `nil` here. Two items held back at one path are two entries.
    public let item: String?

    public init(path: String, flag: String, reason: String, item: String? = nil) {
        self.path = path
        self.flag = flag
        self.reason = reason
        self.item = item
    }

    init(_ core: MarfaCore.FlaggedFile) {
        path = core.path
        flag = core.flag
        reason = core.reason
        item = core.item
    }
}

/// What confirming a paused removal and a paused drop of new files did.
public struct ConfirmedFolder: Sendable, Hashable {
    /// Deletes queued for the next sync.
    public let deleted: UInt64
    /// Files found in another folder on this Mac, whose items stay.
    public let moved: UInt64
    /// Files removed whose items left elsewhere.
    public let removed: UInt64
    /// Held new files the confirmation released, queued as items.
    public let added: UInt64
    /// Files not let go, because the other folders couldn't all be read.
    public let unsure: [UnsureFile]
    /// Paused files the volume could not take away safely, which stay paused.
    public let refused: [UnsureFile]

    init(_ core: MarfaCore.ConfirmedFolder) {
        deleted = core.deleted
        moved = core.moved
        removed = core.removed
        added = core.added
        unsure = core.unsure.map(UnsureFile.init)
        refused = core.refused.map(UnsureFile.init)
    }
}

public struct UnsureFile: Sendable, Hashable {
    public let path: String
    public let reason: String

    public init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }

    init(_ core: MarfaCore.UnsureFile) {
        path = core.path
        reason = core.reason
    }
}

/// What cancelling a paused removal did.
public struct RestoredRemoval: Sendable, Hashable {
    /// Files gone from the disk, written back.
    public let putBack: UInt64
    /// Items that left elsewhere, restored at the next sync.
    public let restored: UInt64
    public let pull: FolderPull

    init(_ core: MarfaCore.RestoredRemoval) {
        putBack = core.putBack
        restored = core.restored
        pull = FolderPull(core.pull)
    }
}
#endif
