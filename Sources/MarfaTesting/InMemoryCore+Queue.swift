#if DEBUG
import Foundation
import enum Marfa.ItemID
import MarfaCore

extension InMemoryCore {
    func queue() throws -> [QueuedWrite] {
        state.withLock { state in
            state.queueReads += 1
            return state.entries.filter(\.inQueue).map(\.write)
        }
    }

    func queueNamed(ids: [String]) throws -> [QueuedWrite] {
        let named = Set(ids)
        return state.withLock { state in
            state.entries.filter { $0.inQueue && named.contains($0.write.id) }.map(\.write)
        }
    }

    func drain(stop: Stop?) throws -> DrainReport {
        draining.lock()
        defer { draining.unlock() }
        var report = DrainReport(
            answered: 0, held: 0, undelivered: 0, unsent: 0, unmade: 0, unavailable: nil, verdicts: [],
            stopped: nil, unclaimedSources: [], retryAfterSeconds: nil)
        var priorSent = false
        var pending = state.withLock { state in
            state.clearSelfClearing()
            return state.entries.filter { $0.inQueue && $0.write.verdict == nil }.map(\.write.id)
        }
        var offered = Set(pending)
        do {
            var index = 0
            while index < pending.count {
                let id = pending[index]
                index += 1
                let step = state.withLock { state -> State.Readiness in
                    switch state.readiness(of: id) {
                    case .ready(_, let choose):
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
                                if let at = state.at(id) { state.entries[at].sent = priorSent }
                                throw error
                            }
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
    var carriesContent: Bool {
        switch self {
        case .createItem, .updateItem, .replaceTags, .writeExtension, .createEdge, .updateEdge, .writeRows: true
        case .deleteItem, .trashNamedItem, .restoreItem, .transitionItem, .deleteEdge, .addTag, .removeTag,
            .deleteExtension, .uploadBlob, .undoRows:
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
        if write.kind.isDelete, (write.baseVersion ?? 0) <= 0 {
            return .refused("the delete has no confirmed server version to remove; read the item before deleting it")
        }
        return .ready(write, verdict)
    }

    mutating func setWaiting(_ id: String) {
        if let index = at(id) { entries[index].write.waiting = true }
    }

    mutating func markInFlight(_ id: String) {
        guard let index = at(id) else { return }
        entries[index].write.waiting = false
        entries[index].sent = true
    }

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
                break
            default:
                entries[index].owedCreatedAt = nil
            }
        }
        return DrainVerdict(
            id: id, kind: write.kind, itemId: write.itemId, edgeId: write.edgeId, verdict: verdict, refusals: 0,
            replayed: false)
    }

    private mutating func rebase(_ at: Int, to version: Int64) {
        entries[at].write.baseVersion = version
        for member in entries[at].write.body.members.indices
        where entries[at].write.body.members[member].key == "version" {
            entries[at].write.body.members[member].value = .integer(version)
        }
    }

    private mutating func queueOwedTimeClear(at index: Int) -> String? {
        guard let owed = entries[index].owedCreatedAt, let item = entries[index].write.itemId else { return nil }
        let named = Properties.string(entries[index].write.body, "occurred_at")
        entries[index].owedCreatedAt = nil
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
            case .deleteItem, .trashNamedItem, .updateItem: break
            default: continue
            }
            rebase(at, to: 1)
        }
    }

    private func editsMoving(onto verdict: Verdict, of index: Int) throws -> Moves? {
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
        let deletes = landed ? behind(.deleteItem) + behind(.trashNamedItem) : []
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

    private static func holds(_ edit: InMemoryCore.Entry, _ answered: JsonObject) -> Bool {
        guard let read = edit.readProperties else { return false }
        let now = Properties.object(answered, "properties") ?? JsonObject(members: [])
        for member in read.members {
            if let sent = sentValue(edit.write.body, member.key), sent.sameBytes(member.value) { continue }
            if !(Properties.value(now, member.key) ?? .null).sameBytes(member.value) { return false }
        }
        return true
    }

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

    private static func carried(_ body: JsonObject) -> [String] {
        var keys: [String] = []
        if let properties = Properties.object(body, "properties") { keys += properties.members.map(\.key) }
        keys += Properties.strings(body, "clear_properties")
        return keys
    }

    private static func sentValue(_ body: JsonObject, _ key: String) -> JsonValue? {
        if let properties = Properties.object(body, "properties"), let value = Properties.value(properties, key) {
            return value
        }
        if Properties.strings(body, "clear_properties").contains(where: { $0.isBytes(key) }) { return .null }
        return nil
    }

    mutating func stopWaiting(on id: String) {
        for index in entries.indices where entries[index].inQueue {
            entries[index].write.dependsOn.removeAll { $0 == id }
        }
    }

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
