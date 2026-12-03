#if DEBUG
import Foundation
import Marfa
import MarfaCore
import Synchronization

/// A working copy with no store, no server and no call into the Rust core, for an app's tests and
/// previews.
///
/// ``copy`` is a real ``WorkingCopy``: its argument checks, change feed and
/// value conversion are the ones the app ships. Only the engine beneath it is
/// a fake, which keeps items, edges and types in memory. An app's view model
/// takes a `WorkingCopy`, and a test or a preview hands it this one.
///
/// ```swift
/// let fake = WorkingCopy.fake(items: [note])
/// let model = NotesModel(copy: fake.copy)
/// ```
///
/// The fake serves these calls:
///
/// - Reads: `items.list(_:sort:)` without `filter`, including `source`, the
///   updated and occurred ranges and a sort on a property, `items.get(_:)`,
///   `items.get(_:includingBin:)`, `edges.get(_:)` for one ID or many,
///   `edges.from(_:)`, `edges.to(_:)`, `edges.ofType(_:)`, the four reads of
///   `catalog`, `catalog.fromServer()`, which throws `noServer` as a copy
///   without a server does, `declaredTypes()` and `status()`.
/// - Search: `search(_:filters:limit:)` and `search(_:inView:limit:)`, answered by SQLite's FTS5 with the
///   `porter unicode61` tokenizer, `bm25` ranking and `snippet` excerpts the core's index uses, so the hits,
///   their order, scores and excerpts are the core's. Each search indexes the rows outside the bin afresh in
///   an in-memory database, which costs a pass over the rows and needs a SQLite built with FTS5 (the system's
///   on Apple platforms). A `filter` throws ``FakeCopyError/unsupported(call:)``. The copy is never filling,
///   so `completeness` is always `.complete`.
/// - Hidden items: a list or search leaves out an `app.*` or `system.*` row unless a request names its hidden type, or
///   one above it, exactly, and a wildcard opens none; a list of the bin's state alone shows them. `declareTypes(_:)`
///   refuses an id outside `app.` as the core does.
/// - Writes: `items.create(_:)` without `sourceId`, including `state`, a
///   capture location and `edges`, `items.update(_:_:)`, including `occurredAt`,
///   `clearOccurredAt` and `clearProperties`, `items.updateAsRead(_:_:)`, `items.delete(_:)`,
///   `items.restore(_:)`, `items.transition(_:to:)`, `tags`, `metadata`,
///   `extensions`, `edges.create`, `edges.check(from:to:type:)`, `edges.check(_:moving:)`, `edges.update(_:_:)`,
///   `edges.delete(_:)` and `declareTypes(_:)`.
/// - Views: `createView`, `changeView`, `deleteView`, `items.views()`, `items.view(_:)`,
///   `items.list(inView:limit:offset:)` and `items.groups(inView:timeZone:)`, over the views it is given
///   or makes. A view write goes straight through, never into the queue, and a change based on an older version
///   merges or throws `versionConflict` as the server does. A view's `filter` is stored but not judged: listing,
///   grouping or searching that view throws ``FakeCopyError/unsupported(call:)``. A view's
///   `query.types` is not checked against the types the fake holds.
/// - The queue: `queue.all()`, `queue.drain()`, `queue.withdraw(_:)`,
///   `queue.release(_:)`, `queue.release(_:ifBlockedFor:)`, `queue.release(reason:)`, `queue.discard(_:)`,
///   `queue.forgetAnswered()`, with or without `ids`, and `queue.takeAnswered()`.
/// - `changes()`, which tells the app's own writes, and the changes ``send(_:)``
///   puts on it, and `updates()`, which tells `.local` and the updates ``sendUpdate(_:)`` scripts.
///
/// - Scripted answers: `items.displays(for:)`, `items.displays(of:)` and `items.linkCandidates(of:in:)` need the
///   core's naming and link-matching rules, which the fake does not copy. They throw
///   ``FakeCopyError/unsupported(call:)`` until the test scripts the answer with ``displays`` or ``linkCandidates``.
///
/// Every other call throws ``FakeCopyError/unsupported(call:)``, including
/// `changes(since:most:)`, since the fake records no changes to name, `counts(of:_:)`, and the
/// reads of body links.
///
/// The fake is not a second engine. A call, or an input to a call, that it
/// cannot match exactly and cheaply throws ``FakeCopyError/unsupported(call:)``
/// instead of being answered differently. That includes a `filter`, an
/// `occurredAt` outside the forms it checks, a capture coordinate that is out
/// of range or has no partner, a body that links to another item, a tag with
/// surrounding whitespace, a value for any field other than a string field, an
/// enum field that lists its values or a status field, which it judges, and
/// `declareTypes(_:)` with provenance, a status field, status words or a table. A type it holds answers the tables it
/// was given and a subtype the ones it inherits. A filter that names
/// `status_group` is a `filter`, so the fake does not answer it.
///
/// The fake judges a status word as the core does: it refuses `invalid_properties`
/// for a create that names a word the type does not declare, for an update that
/// changes the word to one, and for a move to a type that does not declare the
/// word the item holds. A stored word an update leaves alone stands. The fake
/// also differs from a real copy in these ways:
///
/// - A drain answers each write with the verdict ``verdict`` chooses, one drain
///   at a time. A refused write puts back the row it changed, as the real copy
///   shows it after the server refused; a write that depends on a refused or
///   dead one is refused unsent, and one that depends on a blocked or
///   unanswered one waits. A write to an item depends on the item's create
///   until the server takes it, and a write to an edge on the edge's create and
///   on the create of the item that showed the edge; a write behind a blocked
///   or dead write that is no create depends on nothing and goes, though it
///   follows that write. A write behind one with no verdict, or blocked
///   `credentialRefused`, waits until that one is answered. A write a drain
///   offered and left unanswered is in flight: no verdict, and not waiting. A
///   drain first puts what it held, and a write blocked `credentialRefused`,
///   back to unanswered. `queue.withdraw(_:)` refuses what waits for the write,
///   unless it is the create of an item in ``landedCreates``, and
///   `queue.release(_:)` sends a blocked, dead or unsent-refused write and the
///   writes refused with it again, under a fresh key where the core spends
///   one. A tag replacement released under that fresh key names no tags it read.
///   The instance checks the core makes on a release are not made. The copy lays the writes still waiting
///   (unanswered, blocked or dead) over what the answered ones made, except an update queued exact on a version the
///   item is no longer at, which shows nothing unless an unanswered create or update of the item from the copy is
///   ahead of it (`queue-and-verdicts/laid-update-exact`). Once a later write from the copy to the same
///   item or edge is answered `accepted`, it stops laying a blocked or dead write's effect on the fields, tags or
///   state that write set, and keeps laying the rest; `merged` covers nothing. The write keeps its verdict and body,
///   clearing answered writes leaves the cover as it is, and a release lays the whole write and sends its whole body
///   again. A release leaves a write the server already received marked sent, so a later clear does not rewrite the
///   body that was sent. An item create or update the chooser answers `accepted` or `merged` carries
///   ``QueuedWrite/answer`` once the drain ends, shaped as the server's `ItemWithMetadata`: an `item` with its
///   `version`, the one the fake moved the row to, and the properties, state, tier and times the row holds then, and
///   `metadata` with its `tags` and no extension data. It holds no `web_url`, `app_url` or `last_activity_at`, which
///   need a server, and a merged answer holds no `conflict_resolution`. Any other write, and any other verdict,
///   leaves it `nil`.
///   A clear of a create that has already been sent throws ``FakeCopyError/unsupported(call:)`` unless
///   ``answeredCreatedAt`` names the creation time the answer will carry. The accepting drain then sends that time
///   once, when it differs from the time the create named.
/// - A row or edge it makes is at version 0 until a drain takes the create,
///   which gives it version 1, and an edit a drain takes, accepted or merged,
///   moves the row to the next version, as the real copy shows the answers. A
///   delete or an edit queued at version 0 behind its own item's create is
///   rebased to version 1 when that create is taken, which is the version the
///   create made. A read that finds the item further on is not one the fake
///   can script. An edit of an item waiting behind another edit of it, based on an earlier version, is sent on the
///   version that edit's `accepted` answer moved the row to where the answer still holds each value the edit read
///   and did not send at that value (`queue-and-verdicts/edit-on-answer`), so two quick edits of one item are the
///   second on the version the first made. Any other such edit is sent on the version it was queued on, or on the
///   edit ahead's version where it is not exact, shares a property with it and was read after it, as the real copy
///   sends it. Where the real copy would change the edit on the way, or rests on another device's write, the drain
///   throws ``FakeCopyError/unsupported(call:)`` before it takes the answer, and leaves that write unsent: an edit
///   behind one answered `merged`, an edit that sends its properties whole, one that carries a property at the value
///   it read, and one that clears a property it read no value for. An edit behind a `conflicted`, refused, dead or
///   blocked answer goes back to the edit ahead's version where the two share a property, the edit is not exact and
///   was read after it (`back_to`), and stays otherwise; behind one blocked `credentialRefused` it waits. A conflicted
///   answer that a later edit continues onto the copy also throws.
///   A delete behind an edit is sent on the version the answer made where the
///   item the delete read is the item the answer holds, as the real copy sends it
///   (`queue-and-verdicts/delete-follows-answer`), and stays on its own version otherwise.
///   A transition and a tag leave the version where it was. A
///   delete is refused unsent only where the real copy refuses one: a delete
///   of an item it holds at version 0 with no create unanswered.
/// - An edit of an item that the verdict chooser answers `conflicted` lays the fields the verdict does not name and
///   leaves the ones it does, which is where the core keeps the server's own value. The row stays at the version the
///   server's answer left it, and the fake makes no conflicted copy to show the values set aside. A drain that would
///   send a later unsent edit onto that copy throws ``FakeCopyError/unsupported(call:)``: the verdict names no
///   strategy and no values the copy holds. A later edit stays on the item when it changes a field the verdict does
///   not name, repeats a copied field unchanged, was read at an earlier version, or changes the type's link from a
///   value.
/// - An extension write or delete takes a `readRevision` and drops it: the fake holds no extension namespace to
///   compare it to, so only the verdict chooser, which stands for the server, can block such a write as a conflict.
///   An empty `readRevision` throws `invalid`, as the core does.
/// - It knows only the types it was given and the ones the app declares, not
///   Marfa's built-in catalog. `edges.create`, `edges.check`,
///   `items.create(edges:)`, `edges.update` moving an end and `items.update` changing an item's type refuse as the
///   core does, from the types and edges it holds, with the core's code, message and `details`: an end the edge
///   type does not admit, nesting under a flat edge type, an end in the bin, an edge of a triple it holds, an end
///   that already holds the one edge of the type it may, and a cycle through held edges (an edge an update moves is
///   left out of these). A retype is refused when an edge the item holds would no longer fit its new type.
/// - It holds no table, since it has no server to fill one from: `tables.held()` answers none and `tables.letGo`
///   answers `false`, and `tables.write` and `tables.undo` refuse an item it does not hold. Every other table call,
///   `tables.write` and `tables.undo` for an item it holds included, throws ``FakeCopyError/unsupported(call:)``.
/// - A search finds an item again once it is restored from the bin, as the contract says. A real copy does not
///   until it reads the row again (withmarfa/marfa#2526).
///
/// The module compiles only in a debug build, so a release build holds none of it.
public final class FakeCopy: Sendable {
    /// The copy to hand to the code under test.
    public let copy: WorkingCopy

    private let core: InMemoryCore
    private let chooser = Chooser()
    private let scripted = Mutex(PublicAnswers())

    init(core: InMemoryCore) {
        self.core = core
        copy = WorkingCopy(core: core)
        core.chooseVerdicts { [chooser] write in chooser.verdict(Marfa.QueuedWrite(write))?.core }
    }

    /// The ids of the writes a drain sent and the fake has not put back, which the fake's own tests check.
    var sentWrites: Set<String> { core.state.withLock { Set($0.entries.filter(\.sent).map(\.write.id)) } }

    private func script(_ change: (inout PublicAnswers) -> Void) {
        scripted.withLock { held in
            change(&held)
            core.scripted.withLock { $0 = held.inCoreTypes }
        }
    }

    /// Tells every stream `copy.changes()` handed out of `change`, as if the
    /// copy had made it.
    public func send(_ change: Marfa.Change) {
        copy.announce(change)
    }

    /// Delivers `update` as given through the copy's own ``WorkingCopy/updates()``, to every sequence held now.
    ///
    /// The update's connection, fill and `lastSynced` also become what later updates tell, so a test drives an
    /// app's handling of ``CopyUpdate``s through the code the app runs. The copy has no server, so it reports
    /// `.local` and does nothing else by itself: call this after `copy.updates()`, which resets the connection as
    /// its first sequence begins.
    ///
    /// ```swift
    /// var updates = fake.copy.updates().makeAsyncIterator()
    /// fake.sendUpdate(CopyUpdate(reread: .everything, connection: .offline(.noConnection(message: "off"))))
    /// ```
    public func sendUpdate(_ update: CopyUpdate) {
        copy.script(update)
    }

    /// Every write the copy received, in order, with the verdict it holds now.
    ///
    /// A write stays here after `queue.forgetAnswered()`, `queue.takeAnswered()`
    /// or `queue.discard(_:)` takes it out of the queue.
    public var writes: [Marfa.QueuedWrite] {
        core.writes.map(Marfa.QueuedWrite.init)
    }

    /// Scripts folder writes and reads, leaving unset calls unsupported.
    public var folderSettings: FolderSettingsScript {
        get { core.folderSettings.withLock { $0 } }
        set { core.folderSettings.withLock { $0 = newValue } }
    }

    /// Scripts the name and preview `copy.items.displays(for:)` and `displays(of:)` answer, once for each input.
    ///
    /// The fake does not work out a name from the type's display hints, as the Rust core does, so the closure says
    /// what an item shows. Without one (the default), both calls throw ``FakeCopyError/unsupported(call:)``.
    ///
    /// ```swift
    /// fake.displays = { input in
    ///     ItemDisplay(name: input.properties["title"]?.string, preview: nil)
    /// }
    /// let shown = try await fake.copy.items.displays(of: [note])
    /// ```
    public var displays: (@Sendable (Marfa.ItemDisplayInput) -> Marfa.ItemDisplay)? {
        get { scripted.withLock { $0.displays } }
        set { script { $0.displays = newValue } }
    }

    /// Scripts what `copy.items.linkCandidates(of:in:)` answers for each target, with the `item` it was asked in.
    ///
    /// The fake does not match a link's name to the items it holds, so the closure gives the whole answer. The
    /// returned ``LinkCandidates/target`` is replaced by the one asked, so the answer stays in order. Without a
    /// closure (the default), the call throws ``FakeCopyError/unsupported(call:)``.
    ///
    /// ```swift
    /// fake.linkCandidates = { target, _ in
    ///     LinkCandidates(target: target, state: .bound, item: "item-1", candidates: ["item-1"])
    /// }
    /// ```
    public var linkCandidates: (@Sendable (_ target: String, _ item: String?) -> Marfa.LinkCandidates)? {
        get { scripted.withLock { $0.linkCandidates } }
        set { script { $0.linkCandidates = newValue } }
    }

    /// Chooses the verdict of each write a drain offers.
    ///
    /// Returning `nil` leaves the write unanswered, as when the server is lost: in flight, with no verdict and not
    /// waiting. The default accepts every write.
    ///
    /// A write that depends on an unanswered or blocked write waits, and one that depends on a refused or dead write
    /// is refused without being offered. A write behind one with no verdict, or blocked `credentialRefused`, waits
    /// without being offered.
    public var verdict: @Sendable (Marfa.QueuedWrite) -> Marfa.Verdict? {
        get { chooser.verdict }
        set { chooser.verdict = newValue }
    }

    /// The creation time a sent create's answer carries, so a clear of that create's time can be sent.
    ///
    /// The core learns this time from the create's receipt. The fake has no receipt, so the closure names it for the
    /// create it is given. Without a closure, or where it returns `nil`, clearing the time of a create that has
    /// already been sent throws ``FakeCopyError/unsupported(call:)`` and leaves the time the create named. When it
    /// returns a time, the accepting drain sends that time once if it differs from the one the create named.
    ///
    /// The closure is called on the copy's queue and must not call back into the copy.
    public var answeredCreatedAt: (@Sendable (Marfa.QueuedWrite) -> String?)? {
        get { chooser.answeredCreatedAt }
        set {
            chooser.answeredCreatedAt = newValue
            let call: (@Sendable (MarfaCore.QueuedWrite) -> String?)?
            if let named = newValue {
                call = { @Sendable write in named(Marfa.QueuedWrite(write)) }
            } else {
                call = nil
            }
            core.state.withLock { $0.answeredCreatedAt = call }
        }
    }

    /// The IDs of the items the server holds although their creates are blocked or dead.
    ///
    /// The read that `queue.withdraw(_:)` makes finds these items. Empty by default.
    ///
    /// Withdrawing the create shows the item at version 1. Queued writes lose their dependency on the create.
    /// An unanswered edit or delete based on version 0 moves to version 1. A write already refused keeps its verdict.
    public var landedCreates: Set<String> {
        get { core.state.withLock { $0.landedCreates } }
        set { core.state.withLock { $0.landedCreates = newValue } }
    }
}

/// The answers an app scripted for the calls that need the Rust core's rules.
struct ScriptedAnswers {
    var displays: (@Sendable (MarfaCore.ItemDisplayInput) -> MarfaCore.ItemDisplay)?
    var linkCandidates: (@Sendable (_ target: String, _ item: String?) -> MarfaCore.LinkCandidates)?
}

/// The same answers in the package's public types, which is what an app scripts.
private struct PublicAnswers: Sendable {
    var displays: (@Sendable (Marfa.ItemDisplayInput) -> Marfa.ItemDisplay)?
    var linkCandidates: (@Sendable (_ target: String, _ item: String?) -> Marfa.LinkCandidates)?

    /// The closures as the core's own calls, so `InMemoryCore` answers in the core's types.
    var inCoreTypes: ScriptedAnswers {
        var answers = ScriptedAnswers()
        answers.displays = displays.map { (shown) -> @Sendable (MarfaCore.ItemDisplayInput) -> MarfaCore.ItemDisplay in
            { (input: MarfaCore.ItemDisplayInput) -> MarfaCore.ItemDisplay in
                let properties = Marfa.JSONObject(input.properties)
                let answer = shown(Marfa.ItemDisplayInput(type: input.type, properties: properties, id: input.id))
                return MarfaCore.ItemDisplay(name: answer.name, preview: answer.preview)
            }
        }
        answers.linkCandidates = linkCandidates.map {
            (found) -> @Sendable (String, String?) -> MarfaCore.LinkCandidates in
            { (target: String, item: String?) -> MarfaCore.LinkCandidates in
                let answer = found(target, item)
                let state: MarfaCore.LinkState =
                    switch answer.state {
                    case .bound: .bound
                    case .ambiguous: .ambiguous
                    case .unresolved: .unresolved
                    }
                return MarfaCore.LinkCandidates(
                    target: target, state: state, item: answer.item, candidates: answer.candidates)
            }
        }
        return answers
    }
}

private final class Chooser: Sendable {
    /// Holds the function in a struct field.
    ///
    /// Held as the `Mutex`'s own value, each read came back inside one more conversion wrapper, so the call for
    /// the thousandth write of a drain stood on a thousand wrappers and overflowed the stack.
    private struct Chosen: Sendable {
        var call: @Sendable (Marfa.QueuedWrite) -> Marfa.Verdict?
    }

    private struct Receipt: Sendable {
        var call: (@Sendable (Marfa.QueuedWrite) -> String?)?
    }

    private let chosen = Mutex(Chosen { _ in .accepted })
    private let receipt = Mutex(Receipt())

    var verdict: @Sendable (Marfa.QueuedWrite) -> Marfa.Verdict? {
        get { chosen.withLock { $0.call } }
        set { chosen.withLock { $0.call = newValue } }
    }

    var answeredCreatedAt: (@Sendable (Marfa.QueuedWrite) -> String?)? {
        get { receipt.withLock { $0.call } }
        set { receipt.withLock { $0.call = newValue } }
    }
}

/// What a fake working copy cannot do.
public enum FakeCopyError: Error, Sendable, Hashable, LocalizedError {
    /// The call is not one the fake serves; `call` names it as the working
    /// copy does, such as `hydrate` or `items.bin`.
    case unsupported(call: String)

    public var errorDescription: String? {
        switch self {
        case .unsupported(let call): "the fake working copy does not support \(call)"
        }
    }
}

extension WorkingCopy {
    /// A working copy that serves what it is given from memory.
    ///
    /// - Parameters:
    ///   - items: The items the copy holds, as a hydration would have left them.
    ///   - edges: The edges it holds.
    ///   - itemTypes: The item types its catalog holds. A create of a type
    ///     outside them and the app's declarations throws `unknownType`.
    ///   - edgeTypes: The edge types its catalog holds.
    ///   - views: The saved views it holds, each as an item of type `system.view` at the version given.
    ///   - displays: The answer to `items.displays`, as ``FakeCopy/displays`` sets it. `nil` leaves the call unsupported.
    ///   - linkCandidates: The answer to `items.linkCandidates`, as ``FakeCopy/linkCandidates`` sets it. `nil` leaves it
    ///     unsupported.
    public static func fake(
        items: [Marfa.Item] = [], edges: [Marfa.Edge] = [], itemTypes: [Marfa.ItemType] = [],
        edgeTypes: [Marfa.EdgeType] = [],
        views: [SavedView] = [],
        displays: (@Sendable (Marfa.ItemDisplayInput) -> Marfa.ItemDisplay)? = nil,
        linkCandidates: (@Sendable (_ target: String, _ item: String?) -> Marfa.LinkCandidates)? = nil
    ) -> FakeCopy {
        let fake = FakeCopy(
            core: InMemoryCore(
                items: items.map(\.core) + views.map(\.held), edges: edges.map(\.core),
                itemTypes: itemTypes.map(\.held),
                edgeTypes: edgeTypes.map(\.held)))
        fake.displays = displays
        fake.linkCandidates = linkCandidates
        return fake
    }
}

extension SavedView {
    fileprivate var held: MarfaCore.Item {
        let at = Minted.now()
        let properties = Properties.served(settings.json.core)
        return MarfaCore.Item(
            id: id, type: InMemoryCore.viewType, properties: properties, state: state.core, tier: .library,
            version: version,
            schemaVersion: 1, source: "device", sourceId: nil, occurredAt: at, createdAt: at, updatedAt: at, tags: [],
            title: Properties.string(properties, "title"), body: nil)
    }
}

extension Marfa.ItemType {
    fileprivate var held: MarfaCore.ItemType {
        let source: MarfaCore.TypeOrigin =
            switch origin {
            case .platform: .platform
            case .registered: .registered
            case .plugin: .plugin
            case .unknown: .unknown
            }
        return MarfaCore.ItemType(
            id: id, label: label, plural: plural, description: description, parent: parent, version: version,
            revision: nil, fields: fields.map(\.held), tables: tables.core, titleField: titleField,
            bodyField: bodyField, nameFromBody: nameFromBody,
            icon: icon, linkField: linkField, roles: roles, feedDays: feedDays.map(Int64.init),
            origin: source, plugin: plugin.map { MarfaCore.TypePlugin(name: $0.name, version: $0.version) },
            creatable: creatable)
    }
}

extension Marfa.TypeField {
    fileprivate var held: MarfaCore.TypeField {
        MarfaCore.TypeField(
            name: name, fieldType: type, required: required, label: label, description: description,
            declaredBy: declaredBy,
            definition: definition.core)
    }
}

extension Marfa.EdgeType {
    fileprivate var held: MarfaCore.EdgeType {
        let placed: MarfaCore.EdgeWrittenFrom =
            switch writtenFrom {
            case .from: .from
            case .to: .to
            case .none: .none
            }
        return MarfaCore.EdgeType(
            id: id, label: label, reverseLabel: reverseLabel, description: description, cardinality: cardinality,
            reverseName: reverseName,
            writtenFrom: placed, fromTypeConstraints: fromTypeConstraints,
            toTypeConstraints: toTypeConstraints, cascadeOnDelete: cascadeOnDelete,
            properties: properties.map(\.held), shipped: shipped, acyclic: acyclic, flat: flat)
    }
}
#endif
