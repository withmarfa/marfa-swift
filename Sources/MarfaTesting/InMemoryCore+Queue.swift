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
        let pending = state.withLock { state in
            state.clearSelfClearing()
            return state.entries.filter { $0.inQueue && $0.write.verdict == nil }.map(\.write.id)
        }
        for id in pending {
            switch state.withLock({ $0.readiness(of: id) }) {
            case .waiting:
                state.withLock { $0.setWaiting(id) }
                report.held += 1
            case .refused(let reason):
                let refusal = Refusal(
                    reason: reason, code: nil, message: nil, fields: [], trashed: false, grant: nil, requestLimit: nil)
                let answered = try state.withLock { try $0.answer(id, .refused(refusal: refusal), sent: false) }
                report.verdicts.append(answered)
                report.unsent += 1
            case .ready(let write, let choose):
                if let verdict = choose(write) {
                    report.verdicts.append(try state.withLock { try $0.answer(id, verdict) })
                    report.answered += 1
                } else {
                    state.withLock { $0.markInFlight(id) }
                    report.undelivered += 1
                }
            }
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
            guard case .refused? = state.entries[at].write.verdict, !state.isWaitedOn(id) else { return false }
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
        let wasAccepted = entries[index].write.verdict == .accepted
        entries[index].write.verdict = verdict
        entries[index].write.waiting = false
        entries[index].write.answeredAt = Minted.now()
        entries[index].sent = sent
        if verdict == .accepted, !wasAccepted { learnCovered(by: index) }
        let write = entries[index].write
        if write.kind == .createItem {
            switch verdict {
            case .accepted, .merged: rebaseBehindTakenCreate(write)
            default: break
            }
        }
        return DrainVerdict(
            id: id, kind: write.kind, itemId: write.itemId, edgeId: write.edgeId, verdict: verdict, refusals: 0,
            replayed: false)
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
            entries[at].write.baseVersion = 1
            for member in entries[at].write.body.members.indices
            where entries[at].write.body.members[member].key == "version" {
                entries[at].write.body.members[member].value = .integer(1)
            }
        }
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
            if Self.continuesOntoCopy(later.write.body, fields: kept) {
                throw FakeCopyError.unsupported(
                    call: "a conflicted edit a later edit continues (edit-follows-copy)")
            }
        }
    }

    /// Whether `body` is a properties-only edit, not exact and not a replacement, that changes only `fields`.
    private static func continuesOntoCopy(_ body: JsonObject, fields: [String]) -> Bool {
        let allowed = ["version", "properties", "clear_properties"]
        guard body.members.allSatisfy({ member in allowed.contains { $0.isBytes(member.key) } }) else { return false }
        var changed: [String] = []
        for member in body.members where member.key.isBytes("properties") {
            guard case .object(let properties) = member.value else { return false }
            changed += properties.members.map(\.key)
        }
        for member in body.members where member.key.isBytes("clear_properties") {
            guard case .array(let names) = member.value else { return false }
            for name in names {
                guard case .string(let key) = name else { return false }
                changed.append(key)
            }
        }
        return !changed.isEmpty && changed.allSatisfy { key in fields.contains { $0.isBytes(key) } }
    }

    /// The core's `stop_waiting_on`: every queued write that depends on `id` no longer does.
    mutating func stopWaiting(on id: String) {
        for index in entries.indices where entries[index].inQueue {
            entries[index].write.dependsOn.removeAll { $0 == id }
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
            entries[released].sent = false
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
    /// that carries content, and one refused unsent while what it waits for is still queued, which a release could
    /// send.
    mutating func forget(only ids: Set<String>?) -> UInt64 {
        var cleared: UInt64 = 0
        for index in entries.indices where entries[index].inQueue {
            let write = entries[index].write
            if let ids, !ids.contains(write.id) { continue }
            let clearable: Bool =
                switch write.verdict {
                case .accepted?, .merged?, .conflicted?: true
                case .refused?:
                    write.body.members.isEmpty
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
