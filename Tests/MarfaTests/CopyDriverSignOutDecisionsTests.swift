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

    // The person answers after the drain delay, so the drain the saved text scheduled comes due while signing out and
    // sends nothing. The drain reads the queue even when it sends nothing, which is how the test knows it has run.
    @Test func textSavedDuringASignOutThatIsCanceledIsStillSent() async throws {
        let rig = try await ACopyDriver.rig()
        let result = try await rig.driver.signOut(
            store: Self.store, using: nil,
            savingTextWith: { _ = try await rig.driver.update(rig.id, rig.edit(["title": "typed"])) },
            deciding: { _ in
                let before = rig.fake.queueReads
                do {
                    try await rig.letTimePass(.milliseconds(600))
                    try await eventually("the drain that came due while signing out ran") {
                        rig.fake.queueReads > before
                    }
                } catch { Issue.record(error) }
                #expect(ACopyDriver.updates(rig).allSatisfy { $0.verdict == nil }, "a drain sent while signing out")
                return .cancel
            })
        #expect(result == .canceled)
        #expect(ACopyDriver.updates(rig).count == 1)
        try await eventually("the text saved during the sign-out was sent") {
            ACopyDriver.updates(rig).allSatisfy { $0.verdict == .accepted }
        }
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

    @Test func keepingTheStoreAsksAgainWhenTheDriverReleasedAWriteOnASpentKeyAfterTheAnswer() async throws {
        let rig = try await ACopyDriver.rig()
        let edit = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        rig.fake.verdict = { _ in ACopyDriverStanding.spent() }
        _ = try await rig.copy.queue.drain()
        let questions = Mutex<[CopyDriver.SignOutQuestion]>([])
        _ = try await rig.driver.signOut(store: Self.store, using: nil) { question in
            let count = questions.withLock { list -> Int in
                list.append(question)
                return list.count
            }
            guard count == 1 else { return .cancel }
            await rig.driver.drainForSignOut()
            return .keepStore
        }
        let asked = questions.withLock { $0 }
        #expect(asked.count == 2, "the app was shown a write the driver would release, and it has since released it")
        guard asked.count == 2 else { return }
        #expect(rig.driver.standings(of: asked[1].writes)[edit.id] == .blocked(.keySpent))
        #expect(asked[1].writes.first?.verdict == asked[0].writes.first?.verdict)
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
        _ = try await rig.driver.updateAsRead(created, Edit(properties: ["title": "M"], baseVersion: 0))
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
