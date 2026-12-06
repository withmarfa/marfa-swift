#if DEBUG
import Foundation
import MarfaTesting
import Synchronization
import Testing

@testable import Marfa

@Suite(.timeLimit(.minutes(1)))
struct ACopyDriverAskingBeforeSigningOut {
    static let refusal = Refusal(reason: "no", code: "no", message: "no")

    static let store = URL(fileURLWithPath: "/nonexistent/store.sqlite")

    static func note(_ rig: ACopyDriver.Rig) async throws -> QueuedWrite {
        let created = try await rig.driver.write {
            try await $0.items.create(Draft(type: "core.note", properties: ["title": "N", "body": "n"]))
        }
        return created
    }

    @Test func theQuestionAndItsDecisionBelongToTheDriver() {
        let question: CopyDriver.SignOutQuestion = .init(writes: [], retry: nil)
        let decision: CopyDriver.SignOutDecision = .cancel
        #expect(question.retry == nil)
        #expect(decision == .cancel)
    }

    @Test func textSavedByTheAppsHookIsInTheQuestionAndAnEditOutsideTheHookIsRefused() async throws {
        let rig = try await ACopyDriver.rig()
        let seen = Mutex<[QueuedWrite]>([])
        let refused = Mutex<Bool?>(nil)
        let result = try await rig.driver.signOut(
            store: Self.store, using: nil,
            savingTextWith: { _ = try await rig.driver.update(rig.id, rig.edit(["title": "typed"])) },
            deciding: { question in
                seen.withLock { $0 = question.writes }
                do {
                    _ = try await rig.driver.update(rig.id, rig.edit(["title": "late"]))
                    refused.withLock { $0 = false }
                } catch { refused.withLock { $0 = true } }
                return .cancel
            })
        #expect(result == .canceled)
        #expect(seen.withLock { $0 }.map(\.kind) == [.updateItem], "the text the hook saved was not offered")
        #expect(refused.withLock { $0 } == true, "an edit made while the app decided was taken")
    }

    @Test func aHookThatThrowsStopsTheSignOutWithTheDriverRunning() async throws {
        let rig = try await ACopyDriver.rig()
        await #expect(throws: MarfaError.self) {
            _ = try await rig.driver.signOut(
                store: Self.store, using: nil, savingTextWith: { throw MarfaError.noConnection(message: "x") },
                deciding: { _ in .removeStore })
        }
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
    }

    @Test func keepingTheStoreAsksAgainWhenAWritesStandingChangesAfterTheAnswer() async throws {
        let rig = try await ACopyDriver.rig()
        _ = try await Self.note(rig)
        let questions = Mutex<[CopyDriver.SignOutQuestion]>([])
        rig.fake.verdict = { _ in nil }
        _ = try await rig.driver.signOut(store: Self.store, using: nil) { question in
            let count = questions.withLock { list -> Int in
                list.append(question)
                return list.count
            }
            guard count == 1 else { return .cancel }
            rig.fake.verdict = { _ in .refused(Self.refusal) }
            _ = try? await rig.driver.copy.queue.drain()
            return .keepStore
        }
        let asked = questions.withLock { $0 }
        #expect(asked.count == 2, "the app was told the write stays as it was")
        if asked.count == 2 { #expect(asked[1].writes.first?.verdict != asked[0].writes.first?.verdict) }
    }

    @Test func discardingARefusedWriteTakesItOutAndAsksAgainAboutTheRest() async throws {
        let rig = try await ACopyDriver.rig()
        rig.fake.verdict = { _ in .refused(Self.refusal) }
        let first = try await Self.note(rig).id
        _ = try await Self.note(rig)
        await rig.driver.sendNow()
        let questions = Mutex<[CopyDriver.SignOutQuestion]>([])
        _ = try await rig.driver.signOut(store: Self.store, using: nil) { question in
            let count = questions.withLock { list -> Int in
                list.append(question)
                return list.count
            }
            return count == 1 ? .discard([first]) : .cancel
        }
        let asked = questions.withLock { $0 }
        #expect(asked.count == 2)
        #expect(asked.first?.writes.count == 2)
        #expect(asked.last?.writes.count == 1)
        #expect(asked.last?.retry == .changed)
    }

    @Test func discardingWhatTheCopyWillNotTakeOutSaysNothingWasDiscarded() async throws {
        let rig = try await ACopyDriver.rig()
        rig.fake.verdict = { _ in nil }
        let id = try await Self.note(rig).id
        let questions = Mutex<[CopyDriver.SignOutQuestion]>([])
        _ = try await rig.driver.signOut(store: Self.store, using: nil) { question in
            let count = questions.withLock { list -> Int in
                list.append(question)
                return list.count
            }
            return count == 1 ? .discard([id]) : .cancel
        }
        let asked = questions.withLock { $0 }
        #expect(asked.count == 2)
        #expect(asked.last?.retry == .nothingDiscarded)
    }

    @Test func discardingABlockedCreateWithdrawsItAndItsDependents() async throws {
        let rig = try await ACopyDriver.rig()
        rig.fake.verdict = { write in
            write.kind == .createItem
                ? .blocked(reason: .conflictUnresolved, refusal: Self.refusal) : .accepted
        }
        let write = try await Self.note(rig)
        let create = write.id
        let created = try #require(write.itemId)
        _ = try await rig.driver.update(created, Edit(properties: ["title": "M"], baseVersion: 0))
        await rig.driver.sendNow()
        let questions = Mutex<[CopyDriver.SignOutQuestion]>([])
        _ = try await rig.driver.signOut(store: Self.store, using: nil) { question in
            let count = questions.withLock { list -> Int in
                list.append(question)
                return list.count
            }
            return count == 1 ? .discard([create]) : .cancel
        }
        let asked = questions.withLock { $0 }
        #expect(asked.first?.writes.count == 2)
        #expect((asked.last?.writes.count ?? 0) < 2, "the blocked create stayed: \(String(describing: asked.last))")
    }
}
#endif
