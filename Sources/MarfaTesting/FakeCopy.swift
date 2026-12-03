#if DEBUG
import Foundation
import Marfa
import MarfaCore
import Synchronization

/// A working copy over an in-memory engine, for an app's tests and previews.
///
/// ``copy`` is a real ``WorkingCopy``; only the engine beneath it is fake, with no store, server or Rust core.
///
/// ```swift
/// let fake = WorkingCopy.fake(items: [note])
/// let model = NotesModel(copy: fake.copy)
/// ```
///
/// The fake answers reads, searches (SQLite FTS5 with the core's tokenizer and ranking), item, edge, tag, metadata,
/// extension, type and view writes, the queue and `changes()` and `updates()`. It knows only the types it is given and
/// the ones the app declares, not Marfa's built-in catalog.
///
/// A call, or an input to a call, that it cannot match exactly and cheaply throws ``FakeCopyError/unsupported(call:)``,
/// including any `filter`, `changes(since:most:)`, `counts(of:_:)`, body links and tables, except as noted on
/// ``displays`` and ``linkCandidates``.
///
/// A drain answers each write with the verdict ``verdict`` chooses, and a write that depends on a refused or dead write
/// is refused unsent. An item or edge is at version 0 until a drain takes its create. A drain throws
/// ``FakeCopyError/unsupported(call:)`` where the real copy would change a queued edit on the way.
///
/// Four things differ from a real copy without throwing:
/// - An extension write takes a `readRevision` and compares none, so only ``verdict`` can conflict it.
/// - `tables.held()` answers none and `tables.letGo` answers `false`.
/// - A write's ``QueuedWrite/answer`` holds no `web_url`, `app_url` or `last_activity_at`.
/// - Each search indexes the rows again, which costs a pass over them and needs a SQLite built with FTS5.
///
/// A view's `filter` is stored, and listing, grouping or searching that view throws.
///
/// The module compiles only in a debug build.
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

    var sentWrites: Set<String> { core.state.withLock { Set($0.entries.filter(\.sent).map(\.write.id)) } }

    private func script(_ change: (inout PublicAnswers) -> Void) {
        scripted.withLock { held in
            change(&held)
            core.scripted.withLock { $0 = held.inCoreTypes }
        }
    }

    /// Delivers `change` on every `copy.changes()` stream, as if the copy had made it.
    public func send(_ change: Marfa.Change) {
        copy.announce(change)
    }

    /// Delivers `update` on every ``WorkingCopy/updates()`` sequence now held.
    ///
    /// Call it after `copy.updates()`, which resets the connection as its first sequence begins.
    ///
    /// ```swift
    /// var updates = fake.copy.updates().makeAsyncIterator()
    /// fake.sendUpdate(CopyUpdate(reread: .everything, connection: .offline(.noConnection(message: "off"))))
    /// ```
    public func sendUpdate(_ update: CopyUpdate) {
        copy.script(update)
    }

    /// Every write the copy received, in order, including ones since taken out of the queue.
    public var writes: [Marfa.QueuedWrite] {
        core.writes.map(Marfa.QueuedWrite.init)
    }

    /// Scripts folder writes and reads, leaving unset calls unsupported.
    public var folderSettings: FolderSettingsScript {
        get { core.folderSettings.withLock { $0 } }
        set { core.folderSettings.withLock { $0 = newValue } }
    }

    /// Scripts the answer of `copy.items.displays(for:)` and `displays(of:)`, once for each input.
    ///
    /// Without one, both calls throw ``FakeCopyError/unsupported(call:)``.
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

    /// Scripts the answer of `copy.items.linkCandidates(of:in:)` for each target.
    ///
    /// The returned ``LinkCandidates/target`` is replaced by the one asked. Without a closure, the call throws
    /// ``FakeCopyError/unsupported(call:)``.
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

    /// Chooses the verdict of each write a drain offers, accepting every write by default.
    ///
    /// Returning `nil` leaves the write unanswered, as when the server is lost.
    public var verdict: @Sendable (Marfa.QueuedWrite) -> Marfa.Verdict? {
        get { chooser.verdict }
        set { chooser.verdict = newValue }
    }

    /// The creation time a sent create's answer carries.
    ///
    /// Without it, clearing the time of a create already sent throws ``FakeCopyError/unsupported(call:)``. The
    /// closure runs on the copy's queue and must not call back into the copy.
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
    /// Withdrawing such a create shows the item at version 1.
    public var landedCreates: Set<String> {
        get { core.state.withLock { $0.landedCreates } }
        set { core.state.withLock { $0.landedCreates = newValue } }
    }
}

struct ScriptedAnswers {
    var displays: (@Sendable (MarfaCore.ItemDisplayInput) -> MarfaCore.ItemDisplay)?
    var linkCandidates: (@Sendable (_ target: String, _ item: String?) -> MarfaCore.LinkCandidates)?
}

private struct PublicAnswers: Sendable {
    var displays: (@Sendable (Marfa.ItemDisplayInput) -> Marfa.ItemDisplay)?
    var linkCandidates: (@Sendable (_ target: String, _ item: String?) -> Marfa.LinkCandidates)?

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
    // Held as a struct field: as the Mutex's own value, each read wrapped the function once more, and a drain
    // of a thousand writes overflowed the stack.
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
    /// The fake does not serve `call`, named as the working copy names it, such as `items.bin`.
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
    /// A create of a type outside `itemTypes` and the app's declarations throws `unknownType`.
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
