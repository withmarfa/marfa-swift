#if DEBUG
import Foundation
import enum Marfa.ItemID
import MarfaCore

extension InMemoryCore {
    func queue() throws -> [QueuedWrite] {
        state.withLock { state in state.entries.filter(\.inQueue).map(\.write) }
    }

    /// Offers each write that nothing holds back to the verdict chooser, in
    /// queue order, one drain at a time.
    ///
    /// A write behind one still unanswered waits, and one that depends on a
    /// refused or dead write is refused without being offered. As the core
    /// does, a drain first puts every write it held, and every write blocked
    /// `credentialRefused`, back to unanswered and not waiting.
    func drain(stop: Stop?) throws -> DrainReport {
        draining.lock()
        defer { draining.unlock() }
        var report = DrainReport(
            answered: 0, held: 0, undelivered: 0, unsent: 0, unmade: 0, unavailable: nil, verdicts: [],
            stopped: nil, unclaimedSources: [], retryAfterSeconds: nil)
        // What a write's sent flag was before this drain offered it, so an answer the fake cannot give puts it back.
        var priorSent = false
        var pending = state.withLock { state in
            state.clearSelfClearing()
            return state.entries.filter { $0.inQueue && $0.write.verdict == nil }.map(\.write.id)
        }
        var offered = Set(pending)
        // A conflict the fake cannot place throws after answers already taken in this drain. Replay those before
        // the error leaves, or the rows stay as the refused writes showed them.
        do {
            var index = 0
            while index < pending.count {
                let id = pending[index]
                index += 1
                let step = state.withLock { state -> State.Readiness in
                    switch state.readiness(of: id) {
                    case .ready(_, let choose):
                        // The body is fixed before the chooser runs, as the core marks a write sent before the request.
                        priorSent = state.at(id).map { state.entries[$0].sent } ?? false
                        state.markInFlight(id)
                        guard let at = state.at(id) else { return .waiting }
                        return .ready(state.entries[at].write, choose)
                    case let other: return other
                    }
                }
                switch step {
                case .waiting:
                    state.withLock { $0.setWaiting(id) }
                    report.held += 1
                case .refused(let reason):
                    let refusal = Refusal(
                        reason: reason, code: nil, message: nil, fields: [], trashed: false, grant: nil,
                        requestLimit: nil)
                    let answered = try state.withLock { try $0.answer(id, .refused(refusal: refusal), sent: false) }
                    report.verdicts.append(answered)
                    report.unsent += 1
                case .ready(let write, let choose):
                    if let verdict = choose(write) {
                        let known = offered
                        let answered = try state.withLock { state -> (DrainVerdict, [String]) in
                            let answered: DrainVerdict
                            do {
                                answered = try state.answer(id, verdict)
                            } catch {
                                // An answer the fake cannot give leaves the write as the drain found it, unsent.
                                if let at = state.at(id) { state.entries[at].sent = priorSent }
                                throw error
                            }
                            // A clear queued while the chooser ran is ahead of the follow this answer stored.
                            let fresh = state.entries.compactMap { entry -> String? in
                                let queued = entry.write.id
                                guard entry.inQueue, entry.write.verdict == nil, !known.contains(queued) else {
                                    return nil
                                }
                                return queued
                            }
                            return (answered, fresh)
                        }
                        report.verdicts.append(answered.0)
                        report.answered += 1
                        for queued in answered.1 where offered.insert(queued).inserted { pending.append(queued) }
                    } else {
                        report.undelivered += 1
                    }
                }
            }
        } catch {
            state.withLock { $0.replay() }
            throw error
        }
        state.withLock { $0.replay() }
        return report
    }

    func withdraw(id: String) throws -> [String] {
        try state.withLock { state in
            guard let at = state.at(id) else { throw Refuse.write(id) }
            switch state.entries[at].write.verdict {
            case .dead?, .blocked(.keySpent, _)?, .blocked(.ancestorUnavailable, _)?, .blocked(.conflictUnresolved, _)?,
                .blocked(.failingAlone, _)?, .blocked(.instanceChanged, _)?, .blocked(.recordUnread, _)?,
                .blocked(.serverRestored, _)?:
                let kind = state.entries[at].write.kind
                if kind == .createItem, let item = state.entries[at].write.itemId,
                    state.landedCreates.contains(item)
                {
                    _ = try state.answer(id, .accepted)
                    state.entries[at].inQueue = false
                    state.stopWaiting(on: id)
                    state.replay()
                    return [id]
                }
                state.entries[at].inQueue = false
                for waited in state.unsentDependents(of: id) {
                    let refusal = Refusal(
                        reason: "the \(kind.name) it waits for was withdrawn", code: nil, message: nil, fields: [],
                        trashed: false, grant: nil, requestLimit: nil)
                    _ = try state.answer(waited, .refused(refusal: refusal), sent: false)
                }
                state.entries[at].withdrawn = true
                state.replay()
                return [id]
            default:
                return []
            }
        }
    }

    func release(id: String) throws -> Bool {
        try state.withLock { state in
            guard let at = state.at(id) else { throw Refuse.write(id) }
            let released = state.release(at)
            if released { state.replay() }
            return released
        }
    }

    func releaseIfBlocked(id: String, reason: BlockedReason) throws -> Bool {
        state.withLock { state in
            guard let at = state.at(id), case .blocked(reason, _)? = state.entries[at].write.verdict,
                state.release(at)
            else { return false }
            state.replay()
            return true
        }
    }

    func releaseReason(reason: BlockedReason) throws -> UInt64 {
        state.withLock { state in
            var released: UInt64 = 0
            for id in state.entries.filter(\.inQueue).map(\.write.id) {
                guard let at = state.at(id), case .blocked(reason, _)? = state.entries[at].write.verdict else {
                    continue
                }
                if state.release(at) { released += 1 }
            }
            if released > 0 { state.replay() }
            return released
        }
    }

    func discard(id: String) throws -> Bool {
        try state.withLock { state in
            guard let at = state.at(id) else { throw Refuse.write(id) }
            // A tag refused unsent does not hold its create. `isWaitedOn` counts that tag, which is what keeps an
            // answered write from being forgotten while a release could still send the tag.
            guard case .refused? = state.entries[at].write.verdict, !state.holdsForDiscard(id) else { return false }
            state.entries[at].inQueue = false
            return true
        }
    }

    func forgetAnswered() throws -> UInt64 {
        state.withLock { $0.forget(only: nil) }
    }

    func forgetAnsweredIds(ids: [String]) throws -> UInt64 {
        state.withLock { $0.forget(only: Set(ids)) }
    }

    func takeAnswered() throws -> [QueuedWrite] {
        state.withLock { state in
            let before = state.entries.filter(\.inQueue).map(\.write)
            _ = state.forget(only: nil)
            let left = Set(state.entries.filter(\.inQueue).map(\.write.id))
            return before.filter { !left.contains($0.id) }
        }
    }
}

extension WriteKind {
    /// Whether a refusal of this kind would lose what a person wrote, as the core's `WriteKind::carries_content`
    /// has it.
    ///
    /// Such a write leaves the queue only when discarded. A tag added or removed is not one, whatever its body names.
    var carriesContent: Bool {
        switch self {
        case .createItem, .updateItem, .replaceTags, .writeExtension, .createEdge, .updateEdge, .writeRows: true
        case .deleteItem, .restoreItem, .transitionItem, .deleteEdge, .addTag, .removeTag, .deleteExtension,
            .uploadBlob, .undoRows:
            false
        }
    }
}

extension InMemoryCore.State {
    enum Readiness {
        case waiting
        case refused(String)
        case ready(QueuedWrite, @Sendable (QueuedWrite) -> Verdict?)
    }

    func at(_ id: String) -> Int? {
        entries.firstIndex { $0.inQueue && $0.write.id == id }
    }

    private func answered(of id: String) -> Verdict?? {
        at(id).map { entries[$0].write.verdict }
    }

    /// Whether a write goes, waits or is refused unsent, in the order the core
    /// asks: the write ahead of it first, then what it depends on, then its
    /// own version.
    func readiness(of id: String) -> Readiness {
        guard let index = at(id) else { return .waiting }
        let write = entries[index].write
        if let ahead = write.follows {
            switch answered(of: ahead) {
            case .some(.none), .some(.blocked(.credentialRefused, _)?): return .waiting
            default: break
            }
        }
        for waited in write.dependsOn {
            switch answered(of: waited) {
            case .none, .some(.none), .some(.blocked?): return .waiting
            case .some(.refused?), .some(.dead?):
                let kind = entries[at(waited) ?? index].write.kind
                let verdict: String =
                    if case .dead? = entries[at(waited) ?? index].write.verdict { "dead" } else { "refused" }
                return .refused("the \(kind.name) it waits for was \(verdict)")
            default: break
            }
        }
        if write.kind == .deleteItem, (write.baseVersion ?? 0) <= 0 {
            return .refused("the delete has no confirmed server version to remove; read the item before deleting it")
        }
        return .ready(write, verdict)
    }

    mutating func setWaiting(_ id: String) {
        if let index = at(id) { entries[index].write.waiting = true }
    }

    /// Sent and not answered: in flight, which waits behind nothing.
    mutating func markInFlight(_ id: String) {
        guard let index = at(id) else { return }
        entries[index].write.waiting = false
        entries[index].sent = true
    }

    /// The core's `unblock_self_clearing`: what a drain held, and a write blocked `credentialRefused`, goes back to
    /// unanswered before the drain starts.
    mutating func clearSelfClearing() {
        for index in entries.indices where entries[index].inQueue {
            switch entries[index].write.verdict {
            case nil:
                entries[index].write.waiting = false
            case .blocked(.credentialRefused, _)?:
                entries[index].write.verdict = nil
                entries[index].write.answeredAt = nil
                entries[index].write.answeredAfterSeq = nil
                entries[index].write.waiting = false
            default:
                break
            }
        }
    }

    /// Records the server's answer, or with `sent` false the queue's own refusal, which the core
    /// lets a person release.
    mutating func answer(_ id: String, _ verdict: Verdict, sent: Bool = true) throws -> DrainVerdict {
        guard let index = at(id) else {
            return DrainVerdict(
                id: id, kind: .createItem, itemId: nil, edgeId: nil, verdict: verdict, refusals: 0, replayed: false)
        }
        try refuseEditFollowingCopy(at: index, verdict: verdict)
        let moved = try editsMoving(onto: verdict, of: index)
        let wasAccepted = entries[index].write.verdict == .accepted
        entries[index].write.verdict = verdict
        entries[index].write.answer = nil
        entries[index].write.waiting = false
        entries[index].write.answeredAt = Minted.now()
        entries[index].write.answeredAfterSeq = queueSeq
        entries[index].sent = sent
        if verdict == .accepted, !wasAccepted { learnCovered(by: index) }
        if let moved {
            for (later, version) in moved.edits { rebase(later, to: version) }
            for later in moved.deletes { rebase(later, to: moved.version) }
        }
        let write = entries[index].write
        if write.kind == .createItem {
            switch verdict {
            case .accepted, .merged:
                rebaseBehindTakenCreate(write)
                _ = queueOwedTimeClear(at: index)
            case .blocked:
                // A block is not an answer, so the clear stays until a later accept sends it.
                break
            default:
                entries[index].owedCreatedAt = nil
            }
        }
        return DrainVerdict(
            id: id, kind: write.kind, itemId: write.itemId, edgeId: write.edgeId, verdict: verdict, refusals: 0,
            replayed: false)
    }

    /// Moves an unsent write to `version`: its base and the version its body names.
    private mutating func rebase(_ at: Int, to version: Int64) {
        entries[at].write.baseVersion = version
        for member in entries[at].write.body.members.indices
        where entries[at].write.body.members[member].key == "version" {
            entries[at].write.body.members[member].value = .integer(version)
        }
    }

    /// Queues the clear a sent create still owes.
    ///
    /// It does so once the answer names a creation time different from the time the create sent. The same drain
    /// offers the edit. Answers its id, or nil where none is owed.
    private mutating func queueOwedTimeClear(at index: Int) -> String? {
        guard let owed = entries[index].owedCreatedAt, let item = entries[index].write.itemId else { return nil }
        let named = Properties.string(entries[index].write.body, "occurred_at")
        entries[index].owedCreatedAt = nil
        // The answer kept the time the create named, and named its own creation time. Equal times send no clear.
        guard let named, named != owed else { return nil }
        entries[index].receiptCreatedAt = owed
        let body = JsonObject(members: [
            JsonMember(key: "properties", value: .object(JsonObject(members: []))),
            JsonMember(key: "version", value: .integer(1)),
            JsonMember(key: "occurred_at", value: .string(owed)),
        ])
        return append(
            .updateItem, item: item, baseVersion: 1, body: body, dependsOn: [],
            effect: .edit(
                properties: JsonObject(members: []), replacing: false, cleared: [], type: nil, tier: nil,
                sourceId: nil, occurredAt: owed)
        ).id
    }

    /// Moves a delete or an edit queued at version 0 behind its own create to version 1 when that create is taken.
    ///
    /// Version 1 is the one the create made, and version 0 is one no server mints. A read that finds the item past
    /// that version is not a case this fake can script.
    private mutating func rebaseBehindTakenCreate(_ create: QueuedWrite) {
        for at in entries.indices {
            let entry = entries[at].write
            guard entries[at].inQueue, !entries[at].sent, entry.itemId == create.itemId, entry.baseVersion == 0
            else { continue }
            switch entry.verdict {
            case nil, .blocked?: break
            default: continue
            }
            switch entry.kind {
            case .deleteItem, .updateItem: break
            default: continue
            }
            rebase(at, to: 1)
        }
    }

    /// Where the later unsent edits and deletes of an item go once an earlier edit is answered, as the core's
    /// `move_edits_behind` and `move_deletes_behind` send them.
    ///
    /// An edit based on an earlier version goes on the answer's version (`queue-and-verdicts/edit-on-answer`) only
    /// where the answer still holds each value the edit read and did not send at that value, and an exact edit only
    /// where it was one version behind (`exact-update-behind-own`, `edit-not-on-unheld-answer`). Otherwise an edit
    /// that is not exact, shares a property with the edit ahead and was read after it goes back onto that edit's
    /// version (`back_to`), and any other stays. A delete goes on the answer's version where the item it read is the item
    /// the answer holds (`delete-follows-answer`). A conflicted, refused, dead or blocked answer, but not one blocked
    /// `credentialRefused`, moves an edit only back.
    ///
    /// The core drops from a moved edit each property it carries at the value it read, and each cleared name it read
    /// no value for (`edit-drops-unchanged`), and moves a whole-properties edit onto the answer's. The fake holds
    /// no other device's write, so a case that rests on one, and an edit it would have to strip or send whole,
    /// throws instead.
    private func editsMoving(onto verdict: Verdict, of index: Int) throws -> Moves? {
        // The core's `move_edits_back` runs after a dead answer, after a block that is not `credentialRefused`, and
        // after the read-back that follows a refusal; `move_edits_behind` runs after a conflicted answer, with nothing
        // landed.
        let landed: Bool
        let merged: Bool
        switch verdict {
        case .accepted: (landed, merged) = (true, false)
        case .merged: (landed, merged) = (true, true)
        case .dead, .conflicted, .refused: (landed, merged) = (false, false)
        case .blocked(let reason, _) where reason != .credentialRefused: (landed, merged) = (false, false)
        default: return nil
        }
        guard entries[index].write.kind == .updateItem, let item = entries[index].write.itemId else { return nil }
        let behind = { (kind: WriteKind) -> [Int] in
            entries.indices.filter { at in
                guard at > index, entries[at].inQueue, !entries[at].sent, !entries[at].withdrawn,
                    entries[at].write.kind == kind, entries[at].write.itemId == item
                else { return false }
                switch entries[at].write.verdict {
                case nil, .blocked?: return true
                default: return false
                }
            }
        }
        let later = behind(.updateItem)
        let deletes = landed ? behind(.deleteItem) : []
        if later.isEmpty, deletes.isEmpty { return nil }
        var held = JsonObject(members: [])
        var version: Int64 = 0
        if landed {
            var trial = self
            trial.entries[index].write.verdict = verdict
            trial.entries[index].write.answer = nil
            trial.replay()
            guard case .object(let answer)? = trial.entries[index].write.answer,
                case .object(let row)? = Properties.value(answer, "item"),
                case .integer(let made)? = Properties.value(row, "version")
            else { return nil }
            (held, version) = (row, made)
        }
        var moves = Moves(edits: [], deletes: [], version: version)
        for at in later {
            guard let base = entries[at].write.baseVersion else { continue }
            let edit = entries[at]
            let call = "an edit of an item behind another edit of it"
            if merged, base < version {
                throw FakeCopyError.unsupported(call: "\(call) answered merged (edit-not-on-unheld-answer)")
            }
            let exact = edit.write.body.isExact
            let to: Int64
            if landed, base == version, Self.holds(edit, held) {
                continue
            } else if landed, base < version, !exact || base == version - 1, Self.holds(edit, held) {
                to = version
            } else if let ahead = entries[index].write.baseVersion, base > ahead, !exact,
                !Self.carried(edit.write.body).filter({ name in
                    Self.carried(entries[index].write.body).contains { $0.isBytes(name) }
                }).isEmpty
            {
                to = ahead
            } else {
                continue
            }
            guard case .edit(let properties, let replacing, _, _, _, _, _) = edit.effect else {
                throw FakeCopyError.unsupported(call: "\(call) that this fake cannot move")
            }
            let whole = replacing || edit.write.body.members.contains { $0.key == "properties_mode" }
            if whole, landed, to == version {
                throw FakeCopyError.unsupported(
                    call: "\(call) that sends its properties whole (whole-moved-onto-answer)")
            }
            if let read = edit.readProperties {
                if !whole {
                    for member in properties.members
                    where Properties.value(read, member.key)?.sameBytes(member.value) == true {
                        throw FakeCopyError.unsupported(
                            call: "\(call) carrying a property at the value it read (edit-drops-unchanged)")
                    }
                }
                for name in Properties.strings(edit.write.body, "clear_properties") {
                    if case let was? = Properties.value(read, name), was != .null { continue }
                    throw FakeCopyError.unsupported(
                        call: "\(call) clearing a property it read no value for (edit-drops-unchanged)")
                }
            }
            moves.edits.append((at, to))
        }
        for at in deletes {
            guard let base = entries[at].write.baseVersion, base < version, let read = entries[at].readItem,
                Self.same(read, as: held)
            else { continue }
            moves.deletes.append(at)
        }
        return moves.edits.isEmpty && moves.deletes.isEmpty ? nil : moves
    }

    struct Moves {
        var edits: [(at: Int, to: Int64)]
        var deletes: [Int]
        var version: Int64
    }

    /// Whether the answer holds what `edit` read.
    ///
    /// As the core's `holds` does, it checks each value the edit read and did not send at that value. An edit with
    /// no recorded read holds nothing.
    private static func holds(_ edit: InMemoryCore.Entry, _ answered: JsonObject) -> Bool {
        guard let read = edit.readProperties else { return false }
        let now = Properties.object(answered, "properties") ?? JsonObject(members: [])
        for member in read.members {
            if let sent = sentValue(edit.write.body, member.key), sent.sameBytes(member.value) { continue }
            if !(Properties.value(now, member.key) ?? .null).sameBytes(member.value) { return false }
        }
        return true
    }

    /// Whether the item a delete read is the item the answer holds: the fields the core's `move_deletes_behind`
    /// compares.
    private static func same(_ read: Item, as answered: JsonObject) -> Bool {
        let now = Properties.object(answered, "properties") ?? JsonObject(members: [])
        guard read.properties.members.count == now.members.count,
            read.properties.members.allSatisfy({ Properties.value(now, $0.key)?.sameBytes($0.value) == true }),
            Properties.string(answered, "type") == read.type,
            Properties.string(answered, "tier") == (read.tier ?? .library).name,
            Properties.string(answered, "source") == read.source,
            Properties.string(answered, "source_id") == read.sourceId,
            Properties.string(answered, "occurred_at") == read.occurredAt,
            case .integer(read.schemaVersion)? = Properties.value(answered, "schema_version")
        else { return false }
        return true
    }

    /// Refuses a conflicted answer whose later unsent edit would continue onto the copy.
    ///
    /// `queue-and-verdicts/edit-follows-copy` sends that edit to the conflicted copy. The verdict names the copy
    /// and the fields, not the strategy or the values, and the fake holds no copy, so it refuses rather than leave
    /// the edit on the item.
    private func refuseEditFollowingCopy(at index: Int, verdict: Verdict) throws {
        guard case .conflicted(let sibling, let fields, _) = verdict, let sibling, !sibling.isEmpty,
            entries[index].write.kind == .updateItem, let item = entries[index].write.itemId
        else { return }
        let kept = fields
        guard !kept.isEmpty else { return }
        for later in entries[(index + 1)...] {
            guard later.inQueue, !later.sent, !later.withdrawn, later.write.kind == .updateItem,
                later.write.itemId == item
            else { continue }
            switch later.write.verdict {
            case nil, .blocked?: break
            default: continue
            }
            if continuesOntoCopy(later, fields: kept, from: entries[index]) {
                throw FakeCopyError.unsupported(
                    call: "a conflicted edit a later edit continues (edit-follows-copy)")
            }
        }
    }

    /// Whether `later` changes only copied fields, each from the value the conflicted edit put there.
    ///
    /// A field carried at the bytes it was read at is unchanged. An edit with no recorded read never moves. The copy
    /// holds no value of the type's link, so a change of that link from any value but none stays on the item.
    private func continuesOntoCopy(_ later: InMemoryCore.Entry, fields: [String], from conflicted: InMemoryCore.Entry)
        -> Bool
    {
        guard let read = later.readProperties else { return false }
        let body = later.write.body
        let allowed = ["version", "properties", "clear_properties"]
        guard body.members.allSatisfy({ member in allowed.contains { $0.isBytes(member.key) } }) else { return false }
        let link = later.write.itemId.flatMap { items[$0]?.type }.flatMap { resolvedItemTypes()[$0]?.linkField }
        var changed = false
        for key in Self.carried(body) {
            guard let value = Self.sentValue(body, key) else { continue }
            let was = Properties.value(read, key) ?? .null
            if value.sameBytes(was) { continue }
            let copied: JsonValue? =
                if let link, key.isBytes(link), fields.contains(where: { $0.isBytes(key) }) {
                    .null
                } else if fields.contains(where: { $0.isBytes(key) }) {
                    Self.sentValue(conflicted.write.body, key)
                } else {
                    nil
                }
            guard let copied, copied.sameBytes(was) else { return false }
            changed = true
        }
        return changed
    }

    /// The properties an item edit's body carries: each one it sets, and each one it clears.
    private static func carried(_ body: JsonObject) -> [String] {
        var keys: [String] = []
        if let properties = Properties.object(body, "properties") { keys += properties.members.map(\.key) }
        keys += Properties.strings(body, "clear_properties")
        return keys
    }

    /// What an item edit's body sends for `key`: its value, null where it clears the property, and nothing where it
    /// leaves the property alone.
    private static func sentValue(_ body: JsonObject, _ key: String) -> JsonValue? {
        if let properties = Properties.object(body, "properties"), let value = Properties.value(properties, key) {
            return value
        }
        if Properties.strings(body, "clear_properties").contains(where: { $0.isBytes(key) }) { return .null }
        return nil
    }

    /// The core's `stop_waiting_on`: every queued write that depends on `id` no longer does.
    mutating func stopWaiting(on id: String) {
        for index in entries.indices where entries[index].inQueue {
            entries[index].write.dependsOn.removeAll { $0 == id }
        }
    }

    /// Whether discarding `id` would leave an unanswered or blocked write waiting on nothing.
    ///
    /// A write refused unsent does not count: the core's `held_for` keeps a discard from a write that can still be
    /// sent, and a refused one cannot. An upload is the one sent write that still holds what waits on it.
    func holdsForDiscard(_ id: String) -> Bool {
        let upload = entries.contains { $0.write.id == id && $0.write.kind == .uploadBlob }
        return entries.contains { entry in
            guard entry.inQueue, entry.write.dependsOn.contains(id) else { return false }
            switch entry.write.verdict {
            case nil, .blocked?: return !entry.sent || upload
            default: return false
            }
        }
    }

    /// Whether a write still needs `id`.
    ///
    /// One does that depends on it and is unanswered, blocked, dead or refused without being sent. A write that only
    /// follows it does not wait for it.
    func isWaitedOn(_ id: String) -> Bool {
        entries.contains {
            guard $0.inQueue, $0.write.dependsOn.contains(id) else { return false }
            return switch $0.write.verdict {
            case nil, .blocked?, .dead?: true
            case .refused?: !$0.sent
            case .accepted?, .merged?, .conflicted?: false
            }
        }
    }

    /// The ids of the queued writes never sent, with no verdict or blocked, that wait, through what they depend on,
    /// for `id`.
    func unsentDependents(of id: String) -> [String] {
        var found: [String] = []
        var waited: Set<String> = [id]
        var grown = true
        while grown {
            grown = false
            for entry in entries
            where entry.inQueue && !entry.sent && !found.contains(entry.write.id)
                && !waited.isDisjoint(with: entry.write.dependsOn)
            {
                switch entry.write.verdict {
                case nil, .blocked?: break
                default: continue
                }
                found.append(entry.write.id)
                waited.insert(entry.write.id)
                grown = true
            }
        }
        return found
    }

    /// Puts a blocked, dead or unsent-refused write back to unanswered, as the core's release does.
    ///
    /// The unsent-refused writes that waited for it go back with it. Answers whether it released anything.
    /// A write the server already received stays sent: the core's release does not clear that, and clearing it would
    /// let a later edit rewrite the body that was sent.
    ///
    /// A write refused because what it waited for was withdrawn stays refused. A write blocked
    /// `conflictUnresolved`, `ancestorUnavailable` or `keySpent` goes again under a fresh key.
    mutating func release(_ index: Int) -> Bool {
        switch entries[index].write.verdict {
        case .blocked?, .dead?: break
        case .refused? where !entries[index].sent: break
        default: return false
        }
        if waitsForWithdrawn(entries[index].write) { return false }
        var released = [entries[index].write.id]
        var at = 0
        while at < released.count {
            let id = released[at]
            at += 1
            for other in entries.indices where entries[other].inQueue && entries[other].write.dependsOn.contains(id) {
                guard case .refused? = entries[other].write.verdict, !entries[other].sent,
                    !released.contains(entries[other].write.id), !waitsForWithdrawn(entries[other].write)
                else { continue }
                released.append(entries[other].write.id)
            }
        }
        for id in released {
            guard let released = self.at(id) else { continue }
            switch entries[released].write.verdict {
            case .blocked(.conflictUnresolved, _)?, .blocked(.ancestorUnavailable, _)?, .blocked(.keySpent, _)?:
                entries[released].write.idempotencyKey = ItemID.make()
                // A fresh key is a new write. The tags it read belonged to the key the server already answered.
                if entries[released].write.kind == .replaceTags {
                    entries[released].write.body.members.removeAll { $0.key.isBytes("read_tags") }
                }
            default: break
            }
            entries[released].write.verdict = nil
            entries[released].covered = InMemoryCore.Covered()
            entries[released].write.waiting = false
            entries[released].write.answeredAt = nil
            entries[released].write.answeredAfterSeq = nil
        }
        return true
    }

    /// Whether `write` waits, itself or through writes refused unsent before it, for one a withdraw took out.
    private func waitsForWithdrawn(_ write: QueuedWrite) -> Bool {
        var chain = write.dependsOn
        var seen: Set<String> = []
        while let id = chain.popLast() {
            guard seen.insert(id).inserted else { continue }
            if entries.contains(where: { $0.withdrawn && $0.write.id == id }) { return true }
            guard let index = at(id), case .refused? = entries[index].write.verdict, !entries[index].sent else {
                continue
            }
            chain.append(contentsOf: entries[index].write.dependsOn)
        }
        return false
    }

    /// Clears answered writes, keeping those a waiting write needs, the ones that are blocked or dead, a refused write
    /// of a kind that carries content, and one refused unsent while what it waits for is still queued, which a release
    /// could send.
    mutating func forget(only ids: Set<String>?) -> UInt64 {
        var cleared: UInt64 = 0
        for index in entries.indices where entries[index].inQueue {
            let write = entries[index].write
            if let ids, !ids.contains(write.id) { continue }
            let clearable: Bool =
                switch write.verdict {
                case .accepted?, .merged?, .conflicted?: true
                case .refused?:
                    !write.kind.carriesContent
                        && (entries[index].sent || write.dependsOn.contains { at($0) == nil })
                case .blocked?, .dead?, nil: false
                }
            if clearable, !isWaitedOn(write.id) {
                entries[index].inQueue = false
                cleared += 1
            }
        }
        return cleared
    }
}
#endif
