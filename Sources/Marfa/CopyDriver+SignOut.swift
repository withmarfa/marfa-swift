import Foundation

/// The writes a sign-out would leave unsent, for the app to show the person.
public struct SignOutQuestion: Sendable, Hashable {
    /// Every write the server has not taken, as ``Queue/all()`` shows it.
    public var writes: [QueuedWrite]
}

/// What the app decides about unsent writes before signing out.
public enum SignOutDecision: Sendable, Hashable {
    /// Send them now, then ask again about any the server did not take.
    case sendFirst
    /// Take the named writes out of the queue, then ask again about the rest.
    ///
    /// A refused write is discarded and a blocked or dead one is withdrawn; a write that is neither is left.
    case discard(Set<String>)
    /// Sign out and leave the store, with its unsent writes, for the next sign-in to this server.
    case keepStore
    /// Sign out and remove the store, giving up the unsent writes.
    case removeStore
    /// Stay signed in.
    case cancel
}

/// How ``CopyDriver/signOut(store:using:removingStore:deciding:)`` ended.
public enum SignOutResult: Sendable, Hashable {
    /// Signed out. `unsent` is how many writes were unsent in the store when it closed, whether kept or removed.
    case signedOut(unsent: Int, storeRemoved: Bool)
    /// Nothing changed: the app canceled, and the driver is still running.
    case canceled
    /// The store held writes the app had not been shown, so the app was not signed out and nothing was removed.
    ///
    /// The driver and its copy are closed: open the copy again and sign out again.
    case unsentChanged(UnsentWrites)
}

extension CopyDriver {
    /// Signs out in one call, asking the app what to do about unsent writes first.
    ///
    /// Every waiting edit is queued, then `deciding` is asked about the writes the server has not taken, as often as
    /// the app answers ``SignOutDecision/sendFirst`` or ``SignOutDecision/discard(_:)``. Nothing is signed out or
    /// removed before the app answers, and no write is accepted from the driver meanwhile. With no unsent write
    /// `deciding` is not asked, and the store is removed when `removingStore` is `true`.
    ///
    /// Then the copy closes, the unsent writes are read from `store`, and `authorization` signs out, when there is
    /// one. A store the app chose to remove goes last, only if its unsent writes are still those the app answered
    /// for; otherwise the result is ``SignOutResult/unsentChanged(_:)``. A failure while asking throws with the driver
    /// still running; a later failure throws with the copy closed and the store kept.
    public func signOut(
        store: URL, using authorization: Authorization?, removingStore: Bool = true,
        deciding decide: @Sendable (SignOutQuestion) async -> SignOutDecision
    ) async throws -> SignOutResult {
        try beginSigningOut()
        var removing = removingStore
        var answered: [String] = []
        var decided = false
        do {
            while !decided {
                await flush()
                let unsent = try await copy.queue.all().filter(Self.isUnsent)
                guard !unsent.isEmpty else {
                    answered = []
                    decided = true
                    continue
                }
                answered = unsent.map(\.id)
                switch await decide(SignOutQuestion(writes: unsent)) {
                case .cancel:
                    endSigningOut()
                    return .canceled
                case .sendFirst:
                    _ = try? await copy.queue.drain()
                case .discard(let ids):
                    for write in unsent where ids.contains(write.id) {
                        switch write.verdict {
                        case .refused?: _ = try await copy.queue.discard(write.id)
                        case .blocked?, .dead?: _ = try await copy.queue.withdraw(write.id)
                        default: break
                        }
                    }
                case .keepStore:
                    removing = false
                    decided = true
                case .removeStore:
                    removing = true
                    decided = true
                }
            }
        } catch {
            endSigningOut()
            throw error
        }
        await close()
        let held = try await WorkingCopy.unsentWrites(in: store)
        if removing, !answered.isEmpty, held.writes.map(\.id) != answered {
            return .unsentChanged(held)
        }
        _ = try await authorization?.signOut()
        guard removing else { return .signedOut(unsent: held.writes.count, storeRemoved: false) }
        try await WorkingCopy.remove(store: store, confirming: held)
        return .signedOut(unsent: held.writes.count, storeRemoved: true)
    }

    static func isUnsent(_ write: QueuedWrite) -> Bool {
        switch write.verdict {
        case nil, .refused?, .blocked?, .dead?: true
        case .accepted?, .merged?, .conflicted?: false
        }
    }
}
