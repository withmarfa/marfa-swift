import Foundation

extension CopyDriver {
    /// The writes a sign-out would leave unsent, for the app to show the person.
    public struct SignOutQuestion: Sendable, Hashable {
        /// Why the question is asked again after the app answered ``SignOutDecision/discard(_:)``.
        public enum Retry: Sendable, Hashable {
            /// Discarding took at least one write out and left a write standing differently from what the app was shown,
            /// or the server took a write the app asked to discard.
            case changed
            /// The copy took none of the named writes out, so offering to discard them again does nothing.
            case nothingDiscarded
        }

        /// Every write the server has not taken, as ``Queue/all()`` shows it; ``CopyDriver/standings(of:)`` says where
        /// each stands.
        public var writes: [QueuedWrite]
        /// Why the question is asked again, or `nil` the first time.
        public var retry: Retry?
        /// How many of the writes the app asked to discard the server took before the copy could discard them.
        ///
        /// `writes` is then without them, and may be empty.
        public var sentInstead: Int

        public init(writes: [QueuedWrite], retry: Retry? = nil, sentInstead: Int = 0) {
            self.writes = writes
            self.retry = retry
            self.sentInstead = sentInstead
        }
    }

    /// What the app decides about unsent writes before signing out.
    public enum SignOutDecision: Sendable, Hashable {
        /// Send them now, then ask again about any the server did not take.
        ///
        /// A copy that is not whole is filled first, since only a whole one sends; cancel the sign-out's task to stop
        /// that. The drain runs even while the driver is held, and `afterDrain` gets its report.
        case sendFirst
        /// Take the named writes out of the queue and keep the rest in the store.
        ///
        /// A blocked or dead write is withdrawn first, which refuses the writes waiting on it. Then each named refused
        /// write is discarded, until none more can be. A write that is neither, and a write blocked for a refused sign-in,
        /// is left.
        ///
        /// The question is asked again only when the copy took no write out, the server took one the app named, or a
        /// write left stands differently from what the app was shown. Otherwise the sign-out goes on and leaves the
        /// store, with what is left.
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
        ///
        /// `authorization` is what ``Authorization/signOut()`` answered, so ``SignOutOutcome/notConfirmed`` tells the app
        /// the grant may stand at the server; it is `nil` when no `Authorization` was passed.
        ///
        /// A create the server already had, withdrawn by a discard, leaves the queue as accepted and counts in
        /// `discarded` although the server keeps it.
        case signedOut(unsent: Int, discarded: Int, storeRemoved: Bool, authorization: SignOutOutcome?)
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
        var released: Bool

        init(_ write: QueuedWrite, released: Set<String>) {
            verdict = write.verdict
            waiting = write.waiting
            self.released = released.contains(write.id)
        }
    }

    private struct Agreement {
        var standings: [String: Standing]
        var removing: Bool?
    }

    /// Signs out in one call, asking the app what to do about unsent writes first.
    ///
    /// Each round calls `savingText`, and asks `deciding` about the writes the server has not taken, as often as the
    /// app answers ``SignOutDecision/sendFirst`` or a ``SignOutDecision/discard(_:)`` that leaves something to say.
    /// Nothing is signed out or removed before the app answers.
    ///
    /// With no unsent write `deciding` is not asked, unless the server took a write the app asked to discard, when the
    /// question has no writes and a ``SignOutQuestion/sentInstead``.
    ///
    /// The driver takes no write from the app meanwhile, except while `savingText` runs, which is where an app saves
    /// text a person is still typing through ``update(_:_:)``. A `savingText` that throws stops the sign-out with the
    /// driver still running.
    ///
    /// The driver starts no fill by itself meanwhile and stops one it had started, which goes on if the person stays
    /// signed in.
    ///
    /// After ``SignOutDecision/keepStore`` or ``SignOutDecision/removeStore`` another round runs, and the app is asked
    /// again if any write stands differently from what it was shown. Then the copy closes and `authorization` signs out,
    /// when there is one, and ``SignOutResult/signedOut(unsent:discarded:storeRemoved:authorization:)`` carries its
    /// ``SignOutOutcome``.
    ///
    /// A store being removed goes last, only if each of its unsent writes is one the app answered for; otherwise the
    /// result is ``SignOutResult/unsentChanged(_:)``.
    ///
    /// A failure while asking throws with the driver still running; a later failure throws with the copy closed and the
    /// store kept.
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
            reading: while true {
                try await self.savingText(savingText)
                let unsent = try await copy.queue.all().filter(Self.isUnsent)
                let released = releasedOnce()
                if let agreement = agreed,
                    unsent.allSatisfy({ agreement.standings[$0.id] == Standing($0, released: released) })
                {
                    removing = agreement.removing ?? (unsent.isEmpty ? removingStore : false)
                    answered = Set(unsent.map(\.id))
                    break
                }
                if unsent.isEmpty {
                    removing = removingStore
                    answered = []
                    break
                }
                var question = SignOutQuestion(writes: unsent)
                var shown = Self.standings(of: unsent, released: released)
                while true {
                    let decision = await decide(question)
                    switch decision {
                    case .cancel:
                        endSigningOut()
                        return .canceled
                    case .sendFirst:
                        agreed = nil
                        await drainForSignOut()
                        continue reading
                    case .keepStore, .removeStore:
                        agreed = Agreement(standings: shown, removing: decision == .removeStore)
                        continue reading
                    case .discard(let ids):
                        let taken = try await discard(ids, from: question.writes)
                        discarded += taken
                        let after = try await copy.queue.all()
                        let left = after.filter(Self.isUnsent)
                        let sentInstead = after.count { ids.contains($0.id) && !Self.isUnsent($0) }
                        let released = releasedOnce()
                        let standings = shown.filter { !ids.contains($0.key) }
                        agreed = Agreement(standings: standings, removing: nil)
                        guard
                            taken == 0 || sentInstead > 0
                                || left.contains(where: { standings[$0.id] != Standing($0, released: released) })
                        else { continue reading }
                        question = SignOutQuestion(
                            writes: left, retry: taken == 0 ? .nothingDiscarded : .changed, sentInstead: sentInstead)
                        shown = Self.standings(of: left, released: released)
                    }
                }
            }
        } catch {
            endSigningOut()
            throw error
        }
        await close()
        let held = try await WorkingCopy.unsentWrites(in: store)
        if removing, !Set(held.writes.map(\.id)).isSubset(of: answered) {
            return .unsentChanged(held)
        }
        let outcome = try await authorization?.signOut()
        guard removing else {
            return .signedOut(
                unsent: held.writes.count, discarded: discarded, storeRemoved: false, authorization: outcome)
        }
        try await WorkingCopy.remove(store: store, confirming: held)
        return .signedOut(unsent: held.writes.count, discarded: discarded, storeRemoved: true, authorization: outcome)
    }

    private static func standings(of writes: [QueuedWrite], released: Set<String>) -> [String: Standing] {
        Dictionary(writes.map { ($0.id, Standing($0, released: released)) }, uniquingKeysWith: { first, _ in first })
    }

    private func discard(_ ids: Set<String>, from unsent: [QueuedWrite]) async throws -> Int {
        let queue = copy.queue
        var gone = Set<String>()
        for write in unsent where ids.contains(write.id) && !gone.contains(write.id) {
            switch write.verdict {
            case .blocked(.credentialRefused, _)?: break
            case .blocked?, .dead?:
                guard var withdrawn = try await Self.absentAsGone({ try await queue.withdraw(write.id) }) else {
                    gone.insert(write.id)
                    continue
                }
                // An empty answer means the copy changed while the rows were read, so withdraw once more.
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
