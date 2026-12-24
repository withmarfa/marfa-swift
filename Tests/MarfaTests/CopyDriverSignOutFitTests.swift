#if DEBUG
import Foundation
import MarfaTestSupport
import MarfaTesting
import Synchronization
import Testing

@testable import Marfa

// These cases are Marfa Browser's sign-out tests, run against the driver. The driver's copy is a fake, so the store it
// signs out of is a separate empty one: a result's `unsent` reads that store, and what the fake held is told by the
// questions the app was asked.
@Suite(.timeLimit(.minutes(1)))
struct ACopyDriverSigningOutAsMarfaBrowserDoes {
    static let refusal = Refusal(reason: "validation_error")

    struct Rig {
        let fake: FakeCopy
        let driver: CopyDriver
        let store: URL
    }

    static func rig(_ fake: FakeCopy) async throws -> Rig {
        let store = temporaryStore()
        let empty = try await WorkingCopy.open(store: store)
        await empty.close()
        let driver = CopyDriver(
            copy: fake.copy, hydrating: ACopyDriverHydrating.hydration, pace: ACopyDriver.pace,
            clock: .init(ManualClock()), platform: .silent)
        return Rig(fake: fake, driver: driver, store: store)
    }

    static func fake(_ count: Int) async throws -> (fake: FakeCopy, ids: [String]) {
        let fake = WorkingCopy.fake(itemTypes: [ACopyDriver.noteType])
        var ids: [String] = []
        for _ in 0..<count {
            let created = try await fake.copy.items.create(Draft(type: "core.note", properties: ["body": "a"]))
            ids.append(try #require(created.itemId))
        }
        _ = try await fake.copy.queue.drain()
        _ = try await fake.copy.queue.forgetAnswered()
        return (fake, ids)
    }

    static func edit(_ id: String, _ value: String, in fake: FakeCopy) async throws -> QueuedWrite {
        let version = try #require(try await fake.copy.items.get(id)).version
        return try await fake.copy.items.update(id, Edit(properties: ["body": .string(value)], baseVersion: version))
    }

    // A copy holding an item made here whose create the server set aside, and an edit of that item, which waits on it.
    static func heldCreateWithEdit() async throws -> (fake: FakeCopy, create: String, edit: String) {
        let fake = WorkingCopy.fake(itemTypes: [ACopyDriver.noteType])
        fake.verdict = { write in write.kind == .createItem ? .blocked(reason: .keySpent) : nil }
        let create = try await fake.copy.items.create(Draft(type: "core.note", properties: ["body": "New"]))
        let item = try #require(create.itemId)
        let version = try #require(try await fake.copy.items.get(item)).version
        let edit = try await fake.copy.items.update(
            item, Edit(properties: ["body": .string("typed")], baseVersion: version))
        _ = try await fake.copy.queue.drain()
        let queue = try await fake.copy.queue.all()
        #expect(queue.first { $0.id == edit.id }?.dependsOn == [create.id])
        return (fake, create.id, edit.id)
    }

    static func asking(
        _ rig: Rig, removingStore: Bool = true,
        answers: @escaping @Sendable (Int, CopyDriver.SignOutQuestion) async -> CopyDriver.SignOutDecision
    ) async throws -> (result: CopyDriver.SignOutResult, questions: [CopyDriver.SignOutQuestion]) {
        let asked = Mutex<[CopyDriver.SignOutQuestion]>([])
        let result = try await rig.driver.signOut(store: rig.store, using: nil, removingStore: removingStore) {
            question in
            let count = asked.withLock { list -> Int in
                list.append(question)
                return list.count
            }
            return await answers(count, question)
        }
        return (result, asked.withLock { $0 })
    }

    @Test func sendingFirstThatWorksSignsOutWithNothingLeftAndAsksOnce() async throws {
        let (fake, ids) = try await Self.fake(1)
        fake.verdict = { _ in nil }
        _ = try await Self.edit(ids[0], "typed", in: fake)
        fake.verdict = { _ in .accepted }
        let rig = try await Self.rig(fake)
        let (result, questions) = try await Self.asking(rig) { _, _ in .sendFirst }
        #expect(questions.count == 1)
        #expect(result == .signedOut(unsent: 0, discarded: 0, storeRemoved: true, authorization: nil))
    }

    @Test func aRefusedWriteIsListedAsRefusedAndDiscardingItSignsOutWithoutAskingAgain() async throws {
        let (fake, ids) = try await Self.fake(1)
        fake.verdict = { _ in .refused(Self.refusal) }
        let refused = try await Self.edit(ids[0], "x", in: fake)
        _ = try await fake.copy.queue.drain()
        let rig = try await Self.rig(fake)
        let (result, questions) = try await Self.asking(rig) { _, _ in .discard([refused.id]) }
        #expect(questions.count == 1)
        #expect(questions.first?.writes.first?.verdict == .refused(Self.refusal))
        #expect(result == .signedOut(unsent: 0, discarded: 1, storeRemoved: true, authorization: nil))
    }

    @Test func aWriteBlockedForTheSignInIsNotTakenOutByADiscard() async throws {
        let (fake, ids) = try await Self.fake(1)
        fake.verdict = { _ in .blocked(reason: .credentialRefused, refusal: nil) }
        let blocked = try await Self.edit(ids[0], "x", in: fake)
        _ = try await fake.copy.queue.drain()
        let rig = try await Self.rig(fake)
        let (result, questions) = try await Self.asking(rig) { count, _ in
            count == 1 ? .discard([blocked.id]) : .cancel
        }
        #expect(result == .canceled)
        #expect(questions.count == 2)
        #expect(questions.last?.retry == .nothingDiscarded)
        #expect(questions.last?.writes.map(\.id) == [blocked.id])
    }

    @Test func discardingTakesOutOnlyWhatWasNamedAndSignsOutKeepingTheRest() async throws {
        let (fake, ids) = try await Self.fake(2)
        fake.verdict = { write in write.itemId == ids[0] ? .refused(Self.refusal) : nil }
        let refused = try await Self.edit(ids[0], "x", in: fake)
        _ = try await Self.edit(ids[1], "y", in: fake)
        _ = try await fake.copy.queue.drain()
        let rig = try await Self.rig(fake)
        let (result, questions) = try await Self.asking(rig) { _, _ in .discard([refused.id]) }
        #expect(questions.count == 1, "the person was asked again although what was left stood as they were told")
        #expect(questions.first?.writes.count == 2)
        #expect(result == .signedOut(unsent: 0, discarded: 1, storeRemoved: false, authorization: nil))
    }

    @Test func discardingEverythingLeavesNothingToKeepSoTheStoreIsRemovedAsAsked() async throws {
        let (fake, ids) = try await Self.fake(1)
        fake.verdict = { _ in .refused(Self.refusal) }
        let refused = try await Self.edit(ids[0], "x", in: fake)
        _ = try await fake.copy.queue.drain()
        let rig = try await Self.rig(fake)
        let (result, _) = try await Self.asking(rig, removingStore: true) { _, _ in .discard([refused.id]) }
        #expect(result == .signedOut(unsent: 0, discarded: 1, storeRemoved: true, authorization: nil))
    }

    @Test func discardingTheWritesThatWaitOnADiscardedOneTakesThemAllAndSignsOut() async throws {
        let (fake, create, edit) = try await Self.heldCreateWithEdit()
        let rig = try await Self.rig(fake)
        let (result, questions) = try await Self.asking(rig) { _, _ in .discard([create, edit]) }
        #expect(questions.count == 1)
        #expect(Set(questions.first?.writes.map(\.id) ?? []) == [create, edit])
        #expect(result == .signedOut(unsent: 0, discarded: 2, storeRemoved: true, authorization: nil))
    }

    @Test func discardingOnlyTheCreateLeavesItsRefusedEditStandingDifferentlyAndAsksAgain() async throws {
        let (fake, create, edit) = try await Self.heldCreateWithEdit()
        let rig = try await Self.rig(fake)
        let (result, questions) = try await Self.asking(rig) { count, _ in
            count == 1 ? .discard([create]) : .cancel
        }
        #expect(result == .canceled)
        #expect(questions.count == 2)
        #expect(questions.last?.retry == .changed)
        #expect(questions.last?.writes.map(\.id) == [edit])
        #expect(questions.last?.writes.first?.verdict != questions.first?.writes.last?.verdict)
    }

    @Test func aDiscardThatTakesNothingAsksAgainAndSaysNothingWasDiscarded() async throws {
        let (fake, create, _) = try await Self.heldCreateWithEdit()
        let rig = try await Self.rig(fake)
        let (result, questions) = try await Self.asking(rig) { count, _ in
            guard count == 1 else { return .cancel }
            _ = try? await fake.copy.queue.release(create)
            return .discard([create])
        }
        #expect(result == .canceled)
        #expect(questions.count == 2)
        let again = try #require(questions.last)
        #expect(again.retry == .nothingDiscarded)
        #expect(again.writes.allSatisfy { $0.verdict == nil })
    }

    @Test func aDiscardThatLeavesAWriteToBeSentAsksAgainAboutIt() async throws {
        let (fake, create, edit) = try await Self.heldCreateWithEdit()
        let created = try #require(try await fake.copy.queue.all().first { $0.id == create }?.itemId)
        fake.landedCreates = [created]
        let rig = try await Self.rig(fake)
        let (result, questions) = try await Self.asking(rig) { count, _ in
            count == 1 ? .discard([create, edit]) : .cancel
        }
        #expect(result == .canceled)
        #expect(questions.count == 2)
        let again = try #require(questions.last)
        #expect(again.writes.map(\.id) == [edit])
        #expect(again.writes.first?.verdict == nil)
        #expect(again.retry == .changed)
    }

    @Test func aWriteADiscardFreedIsToldBeforeATextSaveCanSendIt() async throws {
        let (fake, create, edit) = try await Self.heldCreateWithEdit()
        let created = try #require(try await fake.copy.queue.all().first { $0.id == create }?.itemId)
        fake.landedCreates = [created]
        fake.verdict = { _ in .accepted }
        let rig = try await Self.rig(fake)
        let saves = Mutex(0)
        let asked = Mutex<[CopyDriver.SignOutQuestion]>([])
        let result = try await rig.driver.signOut(
            store: rig.store, using: nil,
            savingTextWith: {
                let count = saves.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count > 1 { _ = try? await fake.copy.queue.drain() }
            },
            deciding: { question in
                let count = asked.withLock { list -> Int in
                    list.append(question)
                    return list.count
                }
                return count == 1 ? .discard([create, edit]) : .cancel
            })
        #expect(result == .canceled)
        let questions = asked.withLock { $0 }
        #expect(questions.count == 2)
        #expect(questions.last?.writes.map(\.id) == [edit])
        #expect(questions.last?.retry == .changed)
    }

    @Test func discardingTwoRefusedEditsTakesBoth() async throws {
        let (fake, ids) = try await Self.fake(2)
        fake.verdict = { _ in .refused(Self.refusal) }
        let first = try await Self.edit(ids[0], "x", in: fake)
        let second = try await Self.edit(ids[1], "y", in: fake)
        _ = try await fake.copy.queue.drain()
        let rig = try await Self.rig(fake)
        let (result, questions) = try await Self.asking(rig) { _, _ in .discard([first.id, second.id]) }
        #expect(questions.count == 1)
        #expect(result == .signedOut(unsent: 0, discarded: 2, storeRemoved: true, authorization: nil))
    }

    @Test func aQueueThatCannotBeReadStopsTheSignOutWithTheDriverRunning() async throws {
        let (fake, _) = try await Self.fake(1)
        let rig = try await Self.rig(fake)
        await fake.copy.close()
        await #expect(throws: (any Error).self) {
            _ = try await rig.driver.signOut(store: rig.store, using: nil) { _ in .removeStore }
        }
    }
}
#endif
