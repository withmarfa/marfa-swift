/// Where an unsent write stands with a ``CopyDriver``: whether the driver will still send it, and if not, what holds it.
///
/// ``CopyDriver/standings`` and ``CopyDriver/standings(of:)`` give one for each write the server has not taken.
public enum WriteStanding: Sendable, Hashable {
    /// The driver sends it by itself: it has no answer yet, and no write it goes after is held.
    ///
    /// Not once the server has refused the copy's key, whichever call it refused: then it is `waitsForSignIn`.
    case willSend
    /// Blocked on a spent key the driver has not released yet; the driver releases it once and sends it under a fresh key.
    ///
    /// Also a write the driver has released, read from before the release.
    ///
    /// Not once the server has refused the copy's key, whichever call it refused: then it is `waitsForSignIn`.
    case willRelease
    /// The server did not accept the sign-in, whether it answered a write or the copy's own follow. The write, and any
    /// write behind it, goes once the copy follows its server again, as it does after ``CopyDriver/use(_:)`` gives it a
    /// sign-in the server accepts.
    case waitsForSignIn
    /// The server accepted the sign-in but it lacks this permission, so the server refuses the write on every send until
    /// it holds the permission.
    case needsPermission(MissingGrant)
    /// The server accepted the sign-in but its key does not claim the source this create names, so it refuses every
    /// create naming the source on each send until the owner allows the key the source.
    case sourceUnclaimed(String)
    /// Held behind the write with this ID, which is not sent without the app or the person acting on it.
    ///
    /// The ID is the write at the end of the chain, never one that is itself held behind another.
    case waitsOn(String)
    /// The server refused it, and it is not sent again.
    case refused
    /// Refused until the ceiling; released by the app or the person.
    case dead
    /// Blocked for this reason, so the driver does not send it until the app or the person releases it.
    ///
    /// A write blocked on a spent key the driver already released once stands here too, since the driver releases a
    /// write once, and so does one named through ``CopyDriver/neverRelease(_:)``. A write blocked for a refused sign-in
    /// is `waitsForSignIn`, `needsPermission` or `sourceUnclaimed`, never here.
    case blocked(BlockedReason)

    /// Whether the driver sends the write without the app or the person acting, for as long as it runs and is not held.
    ///
    /// A write that waits for a sign-in counts: it needs nothing done to it, and ``CopyConnection/keyRefused`` tells the
    /// app the sign-in is the problem. One that needs a permission or a source does not: the owner must allow it.
    public var willBeSent: Bool {
        switch self {
        case .willSend, .willRelease, .waitsForSignIn: true
        case .needsPermission, .sourceUnclaimed, .waitsOn, .refused, .dead, .blocked: false
        }
    }
}

extension WriteStanding {
    static func of(
        _ writes: [QueuedWrite], released: Set<String>, releasedFrom: [String: String] = [:], keyRefused: Bool = false
    ) -> [String: WriteStanding] {
        let unclaimed = Set(writes.compactMap(\.unclaimedSource))
        var standings: [String: WriteStanding] = [:]
        var open: [QueuedWrite] = []
        var parked: [String] = []
        for write in writes {
            switch write.verdict {
            case nil: open.append(write)
            case .accepted?, .merged?, .conflicted?: break
            case .refused?: standings[write.id] = .refused
            case .dead?: standings[write.id] = .dead
            case .blocked(.keySpent, _)?:
                let readBeforeRelease = releasedFrom[write.id] == write.idempotencyKey
                let held = released.contains(write.id) && !readBeforeRelease
                standings[write.id] = held ? .blocked(.keySpent) : .willRelease
            case .blocked(.credentialRefused, let refusal)?:
                if let grant = refusal?.grant {
                    standings[write.id] = .needsPermission(grant)
                } else if !keyRefused, refusal == nil || refusal?.code == "forbidden",
                    let source = write.createdSource, unclaimed.contains(source)
                {
                    standings[write.id] = .sourceUnclaimed(source)
                } else {
                    open.append(write)
                    parked.append(write.id)
                }
            case .blocked(let reason, _)?: standings[write.id] = .blocked(reason)
            }
        }

        var behind: [String: [(id: String, follows: Bool)]] = [:]
        for write in open {
            for dependency in write.dependsOn { behind[dependency, default: []].append((write.id, false)) }
            if let ahead = write.follows { behind[ahead, default: []].append((write.id, true)) }
        }
        // Each pass reaches a write once, so a cycle or a long chain ends. The core refuses a write that depends on a
        // refused or dead one without sending it, and its followers go, so that root holds only through `dependsOn`.
        func hold(by roots: [String], as held: (String) -> WriteStanding) {
            for root in roots {
                let refusing = standings[root] == .refused || standings[root] == .dead
                var reached = [root]
                while let id = reached.popLast() {
                    for next in behind[id] ?? [] where standings[next.id] == nil && !(refusing && next.follows) {
                        standings[next.id] = held(root)
                        reached.append(next.id)
                    }
                }
            }
        }
        hold(by: writes.map(\.id).filter { standings[$0].map { !$0.willBeSent } ?? false }, as: WriteStanding.waitsOn)
        for id in parked where standings[id] == nil { standings[id] = .waitsForSignIn }
        hold(by: parked.filter { standings[$0] == .waitsForSignIn }, as: { _ in .waitsForSignIn })
        for write in open where standings[write.id] == nil { standings[write.id] = .willSend }
        if keyRefused {
            for (id, standing) in standings where standing == .willSend || standing == .willRelease {
                standings[id] = .waitsForSignIn
            }
        }
        return standings
    }
}

extension QueuedWrite {
    fileprivate var createdSource: String? {
        kind == .createItem ? body["source"]?.string : nil
    }

    /// The source a create was refused for, where the refusal is the server's `forbidden` naming no permission.
    fileprivate var unclaimedSource: String? {
        guard case .blocked(.credentialRefused, let refusal?)? = verdict, refusal.grant == nil,
            refusal.code == "forbidden"
        else { return nil }
        return createdSource
    }
}

extension SyncCounts {
    init(counting writes: [QueuedWrite], by standings: [String: WriteStanding]) {
        self.init()
        for write in writes {
            guard let standing = standings[write.id] else { continue }
            if standing.willBeSent { unsent += 1 } else { stuck += 1 }
            if case .waitsOn = standing { waiting += 1 } else if write.waiting { waiting += 1 }
        }
    }
}
