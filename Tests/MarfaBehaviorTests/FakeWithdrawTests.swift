#if DEBUG
import Foundation
import Marfa
import MarfaTesting
import Testing

/// Which writes `queue.withdraw(_:)` takes. A real copy blocks a write only for a server's own reasons, or on a store
/// that was set aside, so the fake's verdict chooser stands for them here.
@Suite(.timeLimit(.minutes(1)))
struct FakeWithdraw {
    static let withdrawable: [Verdict] = [
        .dead, .blocked(reason: .ancestorUnavailable), .blocked(reason: .conflictUnresolved),
        .blocked(reason: .failingAlone), .blocked(reason: .instanceChanged), .blocked(reason: .recordUnread),
        .blocked(reason: .serverRestored),
    ]

    static let kept: [Verdict] = [
        .blocked(reason: .credentialRefused), .blocked(reason: .keySpent), .refused(Refusal(reason: "no")), .accepted,
    ]

    static func answered(with verdict: Verdict) async throws -> (copy: WorkingCopy, write: QueuedWrite) {
        let fake = WorkingCopy.fake(itemTypes: [ItemsOffline.noteType])
        fake.verdict = { _ in verdict }
        let write = try await fake.copy.items.create(
            Draft(type: "core.note", properties: ["title": "A", "body": "b"]))
        _ = try await fake.copy.queue.drain()
        return (fake.copy, write)
    }

    @Test(arguments: withdrawable)
    func aWriteTheCoreWithdrawsIsTakenOutOfTheQueue(answer: Verdict) async throws {
        let (copy, write) = try await Self.answered(with: answer)
        #expect(try await copy.queue.withdraw(write.id) == [write.id])
        #expect(try await copy.queue.all().isEmpty)
        #expect(try await copy.items.get(try #require(write.itemId)) == nil)
        await copy.close()
    }

    @Test(arguments: kept)
    func aWriteTheCoreDoesNotWithdrawStaysQueued(answer: Verdict) async throws {
        let (copy, write) = try await Self.answered(with: answer)
        #expect(try await copy.queue.withdraw(write.id) == [])
        #expect(try await copy.queue.all().map(\.id) == [write.id])
        await copy.close()
    }

    @Test func everyBlockedReasonIsEitherWithdrawnOrKept() {
        let named = Self.withdrawable.compactMap { if case .blocked(let reason, _) = $0 { reason } else { nil } }
            + Self.kept.compactMap { if case .blocked(let reason, _) = $0 { reason } else { nil } }
        #expect(Set(named) == Set(BlockedReason.allCases))
    }
}
#endif
