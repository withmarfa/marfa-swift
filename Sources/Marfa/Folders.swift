#if os(macOS)
import Foundation
package import MarfaCore
import Synchronization

/// The folders on this Mac: directories whose files Marfa keeps in step with a folder's settings on the server.
///
/// Folders share the registry of the `marfa` command line, so a folder added here appears in `marfa folders list`.
///
/// A new folder's first sync waits for the person: `sync(_:)` returns ``FolderSyncResult/awaitingConfirmation(_:)`` and
/// nothing is written or sent until `confirmFirstSync(in:)`. While `pause(_:)` holds a directory, a call that reads the
/// server's side or writes either side throws ``MarfaError/syncPaused(message:)``.
///
/// One process works a folder at a time. A call that works the folder asks a watch holding it, this app's or the
/// command line's, to let it go, and waits up to 10 seconds:
/// - A watch of this app tells ``FolderEvent/handedOver``, and ``FolderEvent/takenBack`` once the call ends.
/// - If the watch keeps the folder, `forget(_:)` reports it in ``Forgotten/notChanged`` and the other calls throw
///   `MarfaError.readingHandle`.
/// - `watch(_:)` throws `readingHandle` at once while another process holds the folder.
/// - `status(of:)`, `keptFiles(in:)`, `heldFiles(in:)` and `remembering(_:)` ask no watch and still answer.
///
/// A folder is found by the exact bytes of a `URL`'s path, and `URL(filePath:)` decomposes a precomposed name such as
/// `Café`: make a URL from a path string with `URL(fileURLWithFileSystemRepresentation:isDirectory:relativeTo:)`.
public struct Folders: FolderFileManaging {
    /// The server `add(_:following:)`, `sync(_:)`, `restoreRemoval(in:)`, `watch(_:)` and
    /// `keepHeld(in:paths:writeBack:)` with `writeBack: true` reach, and `pause(_:)` and `resume(_:)` report health
    /// to when the credential is available.
    public let server: Server?

    public init(server: Server? = nil) {
        self.server = server
    }

    /// Makes a directory, made if missing, a folder that follows the `system.folder` item `folderId`, and lists it
    /// in the Mac's registry.
    ///
    /// A directory in cloud-synced or network storage is added all the same; ``AddedFolder/storage`` says which.
    public func add(_ directory: URL, following folderId: String) async throws -> AddedFolder {
        let dir = directory.path(percentEncoded: false)
        return AddedFolder(try await run { folders in try folders.add(dir: dir, folder: folderId) })
    }

    public func list() async throws -> [ListedFolder] {
        try await run(reaching: .never) { folders in try folders.list().map(ListedFolder.init) }
    }

    /// Where every file in the folder stands, read from the folder's store without asking the server.
    public func status(of directory: URL) async throws -> FolderStatus {
        let dir = directory.path(percentEncoded: false)
        return FolderStatus(try await run(reaching: .never) { folders in try folders.status(dir: dir) })
    }

    /// Removes the named files that are still unmatched and unchanged, leaving their items in Marfa.
    ///
    /// A file that cannot safely go is returned with its reason.
    public func removeUnmatched(in directory: URL, paths: [String]) async throws -> UnmatchedRemoved {
        try await run(reaching: .never) { folders in
            UnmatchedRemoved(try folders.removeUnmatched(dir: directory.path(percentEncoded: false), paths: paths))
        }
    }

    /// The files Marfa set aside, in path order, even while a watch holds the folder.
    public func keptFiles(in directory: URL) async throws -> [KeptFile] {
        try await run(reaching: .never) { folders in
            try folders.kept(dir: directory.path(percentEncoded: false)).map(KeptFile.init)
        }
    }

    /// Discards unchanged kept files and puts back those a program wrote to.
    ///
    /// Doesn't delete a file whose ``KeptFile/stoppedDiscard`` is set.
    public func discardKept(in directory: URL) async throws -> KeptDiscarded {
        try await run(reaching: .never) { folders in
            KeptDiscarded(try folders.discardKept(dir: directory.path(percentEncoded: false)))
        }
    }

    /// Clears the records of stopped discards at the named paths that ``keptFiles(in:)`` lists, once the person agrees.
    ///
    /// A path keeps its record, with why in ``KeptForgotten/notForgotten``, unless it names such a record and nothing is
    /// at it now. Deletes no file. Needs no server.
    public func forgetKept(in directory: URL, paths: [String]) async throws -> KeptForgotten {
        try await run(reaching: .never) { folders in
            KeptForgotten(try folders.forgetKept(dir: directory.path(percentEncoded: false), paths: paths))
        }
    }

    /// The files whose delete the folder holds, in path order, each with why; needs no server or sign-in.
    public func heldFiles(in directory: URL) async throws -> [HeldFile] {
        try await run(reaching: .never) { folders in
            try folders.held(dir: directory.path(percentEncoded: false)).map(HeldFile.init)
        }
    }

    /// Queues the delete of each named held file's item, checked against its version, for the next sync.
    ///
    /// A file found in another folder as a move comes back in ``SettledHeld/moved`` and its item stays; a path the call
    /// can't settle comes back in ``SettledHeld/notSettled``. Needs no server or sign-in.
    public func trashHeld(in directory: URL, paths: [String]) async throws -> SettledHeld {
        try await run(reaching: .never) { folders in
            SettledHeld(try folders.trashHeld(dir: directory.path(percentEncoded: false), paths: paths))
        }
    }

    /// Keeps each named held file's item and lets the folder's file of it go.
    ///
    /// With `writeBack`, writes the file again where the folder's query holds the item; one it can't write comes back in
    /// ``SettledHeld/notWrittenBack``, and a path it can't settle in ``SettledHeld/notSettled``. Only `writeBack` reads
    /// the sign-in.
    public func keepHeld(in directory: URL, paths: [String], writeBack: Bool = false) async throws -> SettledHeld {
        try await run(reaching: writeBack ? .server : .never) { folders in
            SettledHeld(
                try folders.keepHeld(dir: directory.path(percentEncoded: false), paths: paths, writeBack: writeBack))
        }
    }

    /// Which folders on this Mac remember a directory, such as one the registry no longer lists, and what
    /// forgetting it would release or keep held.
    ///
    /// A held file whose ``WaitingHeldFile/stillWaitsOn`` is empty is decided again at its folder's next sync once the
    /// directory is forgotten, which can send its item to the bin.
    ///
    /// Unless the registry lists the directory, this throws `MarfaError.invalid` for a path that exists and is not a
    /// readable empty directory, ignoring names such as `.DS_Store`. Only reads, and needs no server or sign-in.
    public func remembering(_ directory: URL) async throws -> Remembered {
        let dir = directory.path(percentEncoded: false)
        return Remembered(try await run(reaching: .never) { folders in try folders.remembering(dir: dir) })
    }

    /// Forgets a directory in each folder `remembered` names, once the person confirms it is gone for good.
    ///
    /// Pass the value ``remembering(_:)`` returned, unchanged. A hold shown as releasable is released if it still waits
    /// on this directory alone, and its folder's next sync decides it again. The registry and the bin are untouched.
    ///
    /// A folder is left as it was, and named in ``Forgotten/notChanged``, when:
    /// - another process doesn't let it go;
    /// - its store is no longer the one shown;
    /// - the directory has become occupied;
    /// - the registry lists the directory, in which case ``Forgotten/listed`` is `true`: remove it first, then call
    ///   ``remembering(_:)`` again.
    ///
    /// Throws `MarfaError.invalid` as ``remembering(_:)`` does for an occupied path. Needs no server or sign-in.
    public func forget(_ remembered: Remembered) async throws -> Forgotten {
        let shown = remembered.core
        return Forgotten(try await run(reaching: .never) { folders in try folders.forgetRemembered(remembered: shown) })
    }

    /// Pauses the directory's sync until ``resume(_:)``, and returns whether it was running.
    ///
    /// A watch skips the folder meanwhile. A failed health report to the server does not stop the pause.
    @discardableResult
    public func pause(_ directory: URL) async throws -> Bool {
        let dir = directory.path(percentEncoded: false)
        return try await run(reaching: .whenSignedIn) { folders in try folders.pause(dir: dir) }
    }

    /// Lets a paused directory's sync go on, and returns whether it was paused.
    @discardableResult
    public func resume(_ directory: URL) async throws -> Bool {
        let dir = directory.path(percentEncoded: false)
        return try await run(reaching: .whenSignedIn) { folders in try folders.resume(dir: dir) }
    }

    /// Syncs the folder once: sends what changed on disk, catches up with the server, writes out what the folder's
    /// query matches, and sends the placements of the files it wrote.
    ///
    /// While the first sync waits to be confirmed, this only reads and returns `.awaitingConfirmation`. When the
    /// server can't be reached, the sync still writes out the copy it holds, and ``FolderSync/catchUpError`` says why.
    public func sync(_ directory: URL) async throws -> FolderSyncResult {
        let dir = directory.path(percentEncoded: false)
        return FolderSyncResult(try await run { folders in try folders.sync(dir: dir) })
    }

    /// Lets the folder's first sync go, and returns whether it was waiting; the next `sync(_:)` or `watch(_:)` runs it.
    @discardableResult
    public func confirmFirstSync(in directory: URL) async throws -> Bool {
        let dir = directory.path(percentEncoded: false)
        return try await run(reaching: .never) { folders in try folders.confirmFirstSync(dir: dir) }
    }

    /// Confirms the paused files of one kind, and leaves the other kind paused.
    ///
    /// Confirming a removal queues the deletes for the next sync and takes away the files whose items left elsewhere.
    /// Confirming held new files queues them as new items.
    ///
    /// Pass the ``ToConfirm/digest`` of what the person saw. If other files wait by then, this changes nothing and
    /// throws `MarfaError.validation` with the code `pause_changed`: read ``status(of:)`` and ask the person again.
    /// Without a digest, whatever waits of that kind is confirmed. A digest is of one kind, so pass `nil` with
    /// ``ConfirmKind/every``.
    ///
    /// Throws `MarfaError.firstSyncWaiting` while the first sync waits, and ``MarfaError/syncPaused(message:)`` while
    /// the folder's sync is paused.
    public func confirm(
        _ kind: ConfirmKind, shown digest: String?, in directory: URL
    ) async throws -> ConfirmedFolder {
        let dir = directory.path(percentEncoded: false)
        return ConfirmedFolder(
            try await run(reaching: .never) { folders in
                try folders.confirm(dir: dir, kind: kind.core, digest: digest)
            })
    }

    /// Cancels a paused large removal: files gone from the disk are written back.
    ///
    /// Reads the directory first, so a file that is already back keeps its item. ``RestoredRemoval/moved`` and
    /// ``RestoredRemoval/unsure`` name the files it left out.
    public func restoreRemoval(in directory: URL) async throws -> RestoredRemoval {
        let dir = directory.path(percentEncoded: false)
        return RestoredRemoval(try await run { folders in try folders.restore(dir: dir) })
    }

    /// Takes the folder off this Mac, and leaves its files as plain files.
    ///
    /// Where the app is signed in, first asks the folder's server to drop this copy's status report, and
    /// ``FolderRemoval/reportKept`` says why the server may still hold it.
    ///
    /// Throws `MarfaError.invalid`:
    /// - while writes wait to be sent, so sync first, unless another Marfa instance answers at the folder's server or
    ///   the server can't be asked after one did: the folder is then removed and ``FolderRemoval/files`` names each file
    ///   holding a change it could not send.
    /// - for a path that passes through a symbolic link, unless it is the path the registry lists, which the error
    ///   names.
    ///
    /// A folder whose directory is gone is only taken off the registry. Changes to changed, new and moved files stay in
    /// the directory; a deleted or moved file's change is in no file of the folder.
    public func remove(_ directory: URL) async throws -> FolderRemoval {
        let dir = directory.path(percentEncoded: false)
        return FolderRemoval(try await run(reaching: .whenSignedIn) { folders in try folders.remove(dir: dir) })
    }

    /// Starts keeping the folder in step while the app runs, as `marfa folders watch` does.
    ///
    /// Throws at once when the folder can't be opened, `MarfaError.firstSyncWaiting` while its first sync waits, and
    /// ``MarfaError/syncPaused(message:)`` while its sync is paused.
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

    private enum Reaching {
        case server
        case never
        case whenSignedIn
    }
}

/// A folder kept in step while the app runs.
///
/// Iterate it for what the watch does. The sequence ends without an error after `stop()`, ``FolderEvent/removed`` or
/// ``FolderEvent/unlisted``, and throws a `MarfaError` when the watch fails. Canceling the iterating task stops the
/// watch; leaving a loop early doesn't, so call `stop()`.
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

    /// Stops the watch, and returns once it has let go of the folder; a pass under way finishes first.
    public func stop() async {
        subscription.stop()
        await ending.wait()
    }

    public func makeAsyncIterator() -> Iterator {
        Iterator(events: events.makeAsyncIterator(), watch: self)
    }

    public struct Iterator: AsyncIteratorProtocol {
        var events: AsyncThrowingStream<FolderEvent, any Error>.AsyncIterator
        // Keeps the watch running while it is iterated.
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

// The core calls it on a thread of its own, and holds it until `ended` returns.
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
    case watching(URL, storage: StorageCause?)
    /// The file system reported an error; the watch goes on.
    case watcherFailed(message: String)
    /// Hydrating the folder failed, and the watch tries again after the wait; reported once for each run of failures.
    case retrying(MarfaError, after: Duration)
    /// The server can't be reached, and writes wait; reported when it changes.
    case unreachable(reason: String)
    case reachable
    /// The folder's directory is gone or replaced. The watch holds nothing and looks for it at growing intervals, and
    /// `watchedAgain` follows when it comes back or a folder is added again at its path.
    case waiting(reason: String)
    /// A pass that changed something, or found something new to report.
    case passed(FolderPass)
    /// A call or a command asked for the folder, and the watch let it go. Passes don't run until `takenBack`.
    case handedOver
    /// Another process holds the folder past the time a caller waits, with no call asking for it; reported once, and
    /// `watchedAgain` follows when it lets go.
    case heldElsewhere
    /// The directory's sync was paused with ``Folders/pause(_:)``, and the watch holds nothing until `watchedAgain`.
    case paused
    /// The watch took the folder back once the call or command it was let go to ended, after `handedOver`.
    case takenBack
    /// The watch keeps the folder in step again after `paused` ended, after another process let go of the folder it
    /// held (`heldElsewhere`), or after its directory came back (`waiting`).
    case watchedAgain
    /// The call the folder was let go to removed the folder from this Mac. The watch ends without an error.
    case removed
    /// The folder was taken off the registry while the watch had let it go, for a call or because its directory was
    /// gone, and its state was left. The watch ends.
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
        case .watchedAgain: self = .watchedAgain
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
    public var syncPaused: Bool
    /// The opaque ID this copy reports in server folder status.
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
    public var directory: URL
    public var folderId: String
    public var storage: StorageCause?
    /// `false` when Git could not answer.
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
    public let directory: URL
    /// `false` where only the folder's entry on the registry went; ``reason`` says why.
    public let removed: Bool
    public let reason: String?
    /// The item the folder followed.
    public let folderId: String?
    /// How many writes waited unsent; counted only when another Marfa instance answers at the folder's server.
    public let unsent: UInt64
    /// The files that hold changes the folder could not send; empty does not show that no other file differs.
    public let files: [UnsentFile]
    /// The copy's `folder_store_id`, where the folder's server held or may hold its status report.
    public let copy: String?
    /// Why the folder's server may still hold the copy's status report; `nil` once it holds none.
    public let reportKept: String?

    init(_ core: MarfaCore.FolderRemoval) {
        directory = folderPath(core.dir)
        removed = core.removed
        reason = core.reason
        folderId = core.folder
        unsent = core.unsent
        files = core.files.map(UnsentFile.init)
        copy = core.copy
        reportKept = core.reportKept
    }
}

/// A file whose change the folder's server never received.
public struct UnsentFile: Sendable, Hashable {
    public let change: UnsentChange
    /// `nil` for a deleted file whose path the copy holds no record of.
    public let path: String?
    public let from: String?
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

/// Why a folder's directory is in cloud-synced or network storage, a warning and not a refusal.
public enum StorageCause: Sendable, Hashable {
    case iCloudDrive
    case cloudService
    /// macOS reports the directory as synced by iCloud Drive or another cloud service, and doesn't say which.
    case cloudSynced
    /// A network file system, named as macOS names it, such as `smbfs` or `nfs`.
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
    public var directories: [FlaggedFile]
    public var files: [FileStatus]
    /// A large removal or drop of new files, held until the person confirms it.
    public var paused: FolderPaused
    /// What waits for ``Folders/confirm(_:shown:in:)``, with one entry for each kind.
    ///
    /// Files a confirm could not decide yet are in ``paused`` alone, and the next sync decides them.
    public var toConfirm: [ToConfirm]
    /// Set while the first sync waits for `confirmFirstSync(in:)`.
    public var firstSync: WaitingFirstSync?
    /// Paused with ``Folders/pause(_:)``, which is not `paused`.
    public var syncPaused: Bool
    /// The directories a watch last found it could not watch.
    public var unwatched: UInt64
    /// The last sync, or a running watch, got no usable answer from the folder's server.
    ///
    /// Edits can still wait here, and changes made elsewhere can be missing.
    public var unavailable: Bool
    /// The server gives no fingerprints, so the folder is not protected against a restore of the server.
    public var fingerprintsWithheld: Bool

    public init(
        files: [FileStatus], directories: [FlaggedFile] = [], toConfirm: [ToConfirm] = [],
        paused: FolderPaused = FolderPaused(),
        firstSync: WaitingFirstSync? = nil, syncPaused: Bool = false, unwatched: UInt64 = 0,
        unavailable: Bool = false, fingerprintsWithheld: Bool = false
    ) {
        self.directories = directories
        self.files = files
        self.toConfirm = toConfirm
        self.paused = paused
        self.firstSync = firstSync
        self.syncPaused = syncPaused
        self.unwatched = unwatched
        self.unavailable = unavailable
        self.fingerprintsWithheld = fingerprintsWithheld
    }

    init(_ core: MarfaCore.FolderStatus) {
        self.init(
            files: core.files.map(FileStatus.init), directories: core.directories.map(FlaggedFile.init),
            toConfirm: core.toConfirm.map(ToConfirm.init),
            paused: FolderPaused(core.paused), firstSync: core.firstSync.map(WaitingFirstSync.init),
            syncPaused: core.syncPaused, unwatched: core.unwatched, unavailable: core.unavailable,
            fingerprintsWithheld: core.fingerprintsWithheld)
    }
}

public struct FileStatus: Sendable, Hashable {
    public var path: String
    public var itemId: String?
    public var state: FileState
    /// The kinds of write that wait, such as `create` or `edit`.
    public var waits: [String]
    public var flag: String?
    public var reason: String?
    public var warning: String?

    public enum Hold: String, Sendable {
        case removing
        case unsure
    }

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
    case inStep
    /// A write for the file waits to be sent.
    case waiting
    /// The file isn't sent; ``FileStatus/reason`` says why.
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

/// A large removal, or a large drop of new files, that waits for the person to confirm it.
public struct FolderPaused: Sendable, Hashable {
    /// Files gone from the disk whose deletes aren't sent.
    public var disk: UInt64
    /// Files left in place whose items left the folder's query elsewhere.
    public var pull: UInt64
    /// New files held back for exceeding the addition threshold.
    public var additions: UInt64
    /// New files left on the disk because the query would not hold them and ``OutsideQuery`` is `hold`; confirming
    /// does not release them, so they don't count toward ``isPaused``.
    public var outsideQuery: UInt64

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

/// Which paused files ``Folders/confirm(_:shown:in:)`` confirms.
public enum ConfirmKind: Sendable, Hashable {
    /// Files gone from the disk, and files left in place whose items left the folder's query elsewhere.
    case removals
    /// New files held back for exceeding the addition threshold.
    case additions
    /// Both. No ``ToConfirm`` has it.
    case every

    init(_ core: MarfaCore.ConfirmKind) {
        switch core {
        case .removals: self = .removals
        case .additions: self = .additions
        case .every: self = .every
        }
    }

    var core: MarfaCore.ConfirmKind {
        switch self {
        case .removals: .removals
        case .additions: .additions
        case .every: .every
        }
    }
}

/// The paused files of one kind that wait for the person to confirm them.
public struct ToConfirm: Sendable, Hashable {
    public var kind: ConfirmKind
    public var count: UInt64
    /// Of a removal, the files gone from the disk.
    ///
    /// Confirming moves the item of each to the bin, unless the file moved or may have moved to another folder.
    public var gone: UInt64
    /// Of a removal, the files that confirming takes off the disk, because their items left the query elsewhere.
    public var takenAway: UInt64
    /// Stands for exactly these files.
    ///
    /// Opaque: pass it to ``Folders/confirm(_:shown:in:)`` unchanged.
    public var digest: String

    public init(kind: ConfirmKind, count: UInt64, gone: UInt64 = 0, takenAway: UInt64 = 0, digest: String) {
        self.kind = kind
        self.count = count
        self.gone = gone
        self.takenAway = takenAway
        self.digest = digest
    }

    init(_ core: MarfaCore.ToConfirm) {
        self.init(
            kind: ConfirmKind(core.kind), count: core.count, gone: core.gone, takenAway: core.takenAway,
            digest: core.digest)
    }
}

/// What a sync came to.
public enum FolderSyncResult: Sendable, Hashable {
    case synced(FolderSync)
    /// The first sync waits for `confirmFirstSync(in:)`, so nothing was written or sent.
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
    /// Files it will write into the directory, not counting `left`.
    public let write: UInt64
    /// Files in the directory it will send, as new items or as edits of the items they name.
    public let send: UInt64
    /// Files it will write at a path a file it sends already has; both end up in the folder, one with a number in
    /// its name, and none is written over.
    public let beside: UInt64
    /// Items whose file it will not write, because a file it does not send, such as one it cannot read, is at that
    /// path; that file stays as it is.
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
    /// `nil` until `sync(_:)` has read the folder.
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
    /// The writes the pass sent, the placements of the files its pull wrote included.
    ///
    /// The drain answers every write the folder's store holds, so a verdict can be for an item that isn't a file of this
    /// folder.
    public let drain: DrainReport
    /// Placements another Mac made first, followed instead.
    public let gaveWay: UInt64
    /// `nil` where the copy expired and couldn't be hydrated.
    public let pull: FolderPull?
    /// The files the scan and the pull held, each with why and each once.
    public let flagged: [FlaggedFile]

    init(_ core: MarfaCore.FolderPass) {
        settings = SettingsFileOutcome(core.settings)
        scan = FolderScan(core.scan)
        drain = DrainReport(core.drain)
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
    /// Files whose bytes are as they were but whose create or edit the server hasn't answered; not in `unchanged`.
    public let waiting: UInt64
    public let missing: UInt64
    public let deleted: UInt64
    public let skipped: UInt64
    /// Files moved to another folder on this Mac, so nothing was deleted.
    public let movedAway: UInt64
    /// Deletes a large removal holds back.
    public let paused: UInt64
    /// New files a large drop holds back.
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
    /// Why the server refused a title lookup as a whole, so links by name waited.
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
    /// Files left because a program holds them open for writing; a later pass handles them.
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
    /// The item whose file could not be written.
    ///
    /// Set by a pull for `unwritten`, `outside`, `unsuited` or `absent`, and by a held-file write-back for
    /// `outside_query`; `nil` for a file the scan flagged.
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

/// What confirming paused files did.
public struct ConfirmedFolder: Sendable, Hashable {
    /// Deletes queued for the next sync.
    public let deleted: UInt64
    /// Files found in another folder on this Mac, whose items stay.
    public let moved: UInt64
    /// Files removed whose items left elsewhere.
    public let removed: UInt64
    /// Held new files queued as items.
    public let added: UInt64
    /// Files not let go, because the other folders couldn't all be read.
    public let unsure: [UnsureFile]
    /// Paused files the volume could not take away safely; they stay paused.
    public let refused: [UnsureFile]

    public init(
        deleted: UInt64 = 0, moved: UInt64 = 0, removed: UInt64 = 0, added: UInt64 = 0, unsure: [UnsureFile] = [],
        refused: [UnsureFile] = []
    ) {
        self.deleted = deleted
        self.moved = moved
        self.removed = removed
        self.added = added
        self.unsure = unsure
        self.refused = refused
    }

    init(_ core: MarfaCore.ConfirmedFolder) {
        self.init(
            deleted: core.deleted, moved: core.moved, removed: core.removed, added: core.added,
            unsure: core.unsure.map(UnsureFile.init), refused: core.refused.map(UnsureFile.init))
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
    public let putBack: UInt64
    /// Files that could not be written back, each with the reason.
    ///
    /// Every later sync tries each again.
    public let notWrittenBack: [FlaggedFile]
    /// Files that moved to another folder on this Mac, which has yet to take them.
    ///
    /// Each reason names that folder. A later sync writes each here once that folder has taken it.
    public let moved: [UnsureFile]
    /// Files that may be back in a part of the directory that can't be read.
    ///
    /// Each stays paused: restore again once the directory can be read.
    public let unsure: [UnsureFile]
    /// Items that left elsewhere, restored at the next sync.
    public let restored: UInt64
    public let pull: FolderPull

    init(_ core: MarfaCore.RestoredRemoval) {
        putBack = core.putBack
        notWrittenBack = core.notWrittenBack.map(FlaggedFile.init)
        moved = core.moved.map(UnsureFile.init)
        unsure = core.unsure.map(UnsureFile.init)
        restored = core.restored
        pull = FolderPull(core.pull)
    }
}
#endif
