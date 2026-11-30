#if DEBUG
import MarfaCore

extension InMemoryCore {
    /// What later accepted writes cover of a blocked or dead write, which the copy stops laying over the rows.
    ///
    /// The write keeps its verdict and body. A release clears this, so it lays the whole write again.
    struct Covered {
        /// Every effect is covered.
        var whole = false
        /// The properties covered, and whether a later write replaced them all.
        var properties: [String] = []
        var allProperties = false
        /// The other fields covered, as the body names them.
        var fields: Set<String> = []
        var tags: [String] = []

        func covers(property name: String) -> Bool {
            allProperties || properties.contains { $0.isBytes(name) }
        }

        func covers(tag: String) -> Bool { tags.contains { $0.isBytes(tag) } }

        /// Takes in what `later`, accepted after `earlier`, covers of it.
        mutating func learn(from later: Entry, over earlier: Entry) {
            let (accepted, stuck) = (later.write, earlier.write)
            if stuck.kind.isTagChange, accepted.kind.isTagChange, stuck.itemId != nil, stuck.itemId == accepted.itemId {
                if accepted.kind == .replaceTags {
                    whole = true
                } else if case .tags(let change) = later.effect {
                    switch change {
                    case .add(let tag), .remove(let tag): tags.append(tag)
                    case .replace: break
                    }
                }
            } else if stuck.kind == .updateItem, accepted.kind == .updateItem, stuck.itemId == accepted.itemId,
                case .edit(let set, _, let cleared, let type, let tier, let sourceId, let occurredAt) = later.effect
            {
                properties += set.members.filter { $0.value != .null }.map(\.key) + cleared
                allProperties = allProperties || Properties.string(accepted.body, "properties_mode") == "replace"
                if type != nil { fields.insert("type") }
                if tier != nil { fields.insert("tier") }
                if sourceId != nil { fields.insert("source_id") }
                if occurredAt != nil { fields.insert("occurred_at") }
            } else if stuck.kind == .updateEdge, accepted.kind == .updateEdge, stuck.edgeId == accepted.edgeId,
                case .editEdge(let set, let from, let to) = later.effect
            {
                properties += set.members.map(\.key)
                if from != nil { fields.insert("from_id") }
                if to != nil { fields.insert("to_id") }
            } else if stuck.kind.isStateChange, accepted.kind.isStateChange, stuck.itemId == accepted.itemId {
                whole = true
            } else if stuck.edgeId != nil, stuck.edgeId == accepted.edgeId,
                (stuck.kind == .createEdge || stuck.kind == .updateEdge) && accepted.kind == .deleteEdge
                    || stuck.kind == .deleteEdge && accepted.kind == .createEdge
            {
                whole = true
            }
        }
    }
}

extension InMemoryCore.State {
    /// Tells each blocked or dead write ahead of the write at `index`, which the server just accepted, what it covers.
    mutating func learnCovered(by index: Int) {
        for at in entries.indices[..<index] where entries[at].inQueue && !entries[at].withdrawn {
            switch entries[at].write.verdict {
            case .blocked?, .dead?: entries[at].covered.learn(from: entries[index], over: entries[at])
            default: break
            }
        }
    }
}

extension JsonObject {
    /// The members that `covered` leaves laid.
    func without(_ covered: InMemoryCore.Covered) -> JsonObject {
        JsonObject(members: members.filter { !covered.covers(property: $0.key) })
    }
}

extension WriteKind {
    fileprivate var isTagChange: Bool { self == .addTag || self == .removeTag || self == .replaceTags }

    fileprivate var isStateChange: Bool { self == .deleteItem || self == .restoreItem || self == .transitionItem }
}
#endif
