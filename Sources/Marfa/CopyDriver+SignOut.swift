import Foundation

extension CopyDriver {
    /// The writes a sign-out would leave unsent, for the app to show the person.
    public struct SignOutQuestion: Sendable, Hashable {
        /// Why the question is asked again after the app answered ``SignOutDecision/discard(_:)``.
        public enum Retry: Sendable, Hashable {
            /// Discarding took some writes out and left the others standing differently.
            case changed
            /// The copy took none of the named writes out, so offering to discard them again does nothing.
            case nothingDiscarded
        }

        /// Every write the server has not taken, as ``Queue/all()`` shows it.
        public var writes: [QueuedWrite]
        /// Why the question is asked again, or `nil` the first time.
        public var retry: Retry?
    }

    /// What the app decides about unsent writes before signing out.
    public enum SignOutDecision: Sendable, Hashable {
        /// Send them now, then ask again about any the server did not take.
        case sendFirst
        /// Take the named writes out of the queue, then ask again about the rest.
        ///
        /// A blocked or dead write is withdrawn first, which refuses the writes waiting on it. Then each named refused
        /// write is discarded, until none more can be. A write that is neither is left.
        case discard(Set<String>)
        /// Sign out and leave the store, with its unsent writes, for the next sign-in to this server.
        ///
        /// The question is asked again if a write's standing changes before the sign-out, so the app is never told a
        /// write stays as it was when it now stands differently.
        case keepStore
        /// Sign out and remove the store, giving up the unsent writes.
        ///
        /// Asked again on the same terms as ``keepStore``.
        case removeStore
        /// Stay signed in.
        case cancel
    }

    /// How ``signOut(store:using:removingStore:savingTextWith:deciding:)`` ended.
    public enum SignOutResult: Sendable, Hashable {
        /// Signed out. `unsent` is how many writes were unsent in the store when it closed, whether kept or removed, and
        /// `discarded` how many the app had taken out.
        case signedOut(unsent: Int, discarded: Int, storeRemoved: Bool)
        /// Nothing changed: the app canceled, and the driver is still running.
        case canceled
        /// The store held writes the app had not been shown, so the app was not signed out and nothing was removed.
        ///
        /// The driver and its copy are closed: open the copy again and sign out again.
        case unsentChanged(UnsentWrites)
    }

    private struct Standing: Hashable {
        var verdict: Verdict?
        var waiting: Bool

        init(_ write: QueuedWrite) {
            verdict = write.verdict
            waiting = write.waiting
        }
    }

    private struct Agreement {
        var standings: [String: Standing]
        var removing: Bool
    }

    /// Signs out in one call, asking the app what to do about unsent writes first.
    ///
    /// Each round calls `savingText`, queues every waiting edit, and asks `deciding` about the writes the server has not
    /// taken, as often as the app answers ``SignOutDecision/sendFirst`` or ``SignOutDecision/discard(_:)``. Nothing is
    /// signed out or removed before the app answers. The driver takes no write from the app meanwhile, except while
    /// `savingText` runs, which is where an app saves text a person is still typing through ``update(_:_:)``. A
    /// `savingText` that throws stops the sign-out with the driver still running. With no unsent write `deciding` is not
    /// asked, and the store is removed when `removingStore` is `true`.
    ///
    /// After ``SignOutDecision/keepStore`` or ``SignOutDecision/removeStore`` another round runs, `savingText` once more,
    /// and the app is asked again if any write stands differently from what it was shown. Then the copy closes, the
    /// unsent writes are read from `store`, and `authorization` signs out, when there is one. A store being removed goes
    /// last, only if its unsent writes are exactly those the app answered for, none included when none were shown;
    /// otherwise the result is ``SignOutResult/unsentChanged(_:)``. A failure while asking throws with the driver still
    /// running; a later failure throws with the copy closed and the store kept.
    public func signOut(
        store: URL, using authorization: Authorization?, removingStore: Bool = true,
        savingTextWith savingText: @Sendable () async throws -> Void = {},
        deciding decide: @Sendable (SignOutQuestion) async -> SignOutDecision
    ) async throws -> SignOutResult {
        try beginSigningOut()
        var removing = removingStore
        var answered: Set<String> = []
        var discarded = 0
        do {
            var agreed: Agreement?
            var retry: SignOutQuestion.Retry?
            while true {
                try await self.savingText(savingText)
                try await flush()
                let unsent = try await copy.queue.all().filter(Self.isUnsent)
                if let agreement = agreed, unsent.allSatisfy({ agreement.standings[$0.id] == Standing($0) }) {
                    removing = agreement.removing
                    answered = Set(unsent.map(\.id))
                    break
                }
                if unsent.isEmpty {
                    removing = agreed?.removing ?? removingStore
                    break
                }
                agreed = nil
                answered = Set(unsent.map(\.id))
                let decision = await decide(SignOutQuestion(writes: unsent, retry: retry))
                switch decision {
                case .cancel:
                    endSigningOut()
                    return .canceled
                case .sendFirst:
                    retry = nil
                    _ = try? await copy.queue.drain()
                case .discard(let ids):
                    let taken = try await discard(ids, from: unsent)
                    discarded += taken
                    retry = taken == 0 ? .nothingDiscarded : .changed
                case .keepStore, .removeStore:
                    retry = nil
                    agreed = Agreement(
                        standings: Dictionary(uniqueKeysWithValues: unsent.map { ($0.id, Standing($0)) }),
                        removing: decision == .removeStore)
                }
            }
        } catch {
            endSigningOut()
            throw error
        }
        try await close()
        let held = try await WorkingCopy.unsentWrites(in: store)
        if removing, Set(held.writes.map(\.id)) != answered {
            return .unsentChanged(held)
        }
        _ = try await authorization?.signOut()
        guard removing else {
            return .signedOut(unsent: held.writes.count, discarded: discarded, storeRemoved: false)
        }
        try await WorkingCopy.remove(store: store, confirming: held)
        return .signedOut(unsent: held.writes.count, discarded: discarded, storeRemoved: true)
    }

    private func discard(_ ids: Set<String>, from unsent: [QueuedWrite]) async throws -> Int {
        let queue = copy.queue
        var gone = Set<String>()
        for write in unsent where ids.contains(write.id) && !gone.contains(write.id) {
            switch write.verdict {
            case .blocked?, .dead?:
                guard var withdrawn = try await Self.absentAsGone({ try await queue.withdraw(write.id) }) else {
                    gone.insert(write.id)
                    continue
                }
                if withdrawn.isEmpty {
                    withdrawn = try await Self.absentAsGone({ try await queue.withdraw(write.id) }) ?? [write.id]
                }
                gone.formUnion(withdrawn)
            default: break
            }
        }
        var progressed = true
        while progressed {
            progressed = false
            for write in try await queue.all() where ids.contains(write.id) && !gone.contains(write.id) {
                guard case .refused? = write.verdict else { continue }
                guard try await Self.absentAsGone({ try await queue.discard(write.id) }) ?? true else { continue }
                gone.insert(write.id)
                progressed = true
            }
        }
        return gone.count
    }

    private static func absentAsGone<Result>(_ call: () async throws -> Result) async throws -> Result? {
        do {
            return try await call()
        } catch MarfaError.notFound(code: "queued_write_not_found", _, _) {
            return nil
        }
    }

    static func isUnsent(_ write: QueuedWrite) -> Bool {
        switch write.verdict {
        case nil, .refused?, .blocked?, .dead?: true
        case .accepted?, .merged?, .conflicted?: false
        }
    }
}
