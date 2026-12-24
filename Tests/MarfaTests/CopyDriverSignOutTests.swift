import Foundation
import MarfaTestSupport
import Synchronization
import Testing

@testable import Marfa

@Suite(.timeLimit(.minutes(1)))
struct ACopyDriverSigningOut {
    static func opened() async throws -> (store: URL, driver: CopyDriver) {
        let store = temporaryStore()
        let copy = try await WorkingCopy.open(store: store)
        let driver = CopyDriver(
            copy: copy, hydrating: ACopyDriverHydrating.hydration, pace: ACopyDriver.pace, clock: .init(ManualClock()),
            platform: .silent)
        return (store, driver)
    }

    static func note(_ title: String, in driver: CopyDriver) async throws {
        _ = try await driver.write {
            try await $0.items.create(Draft(type: "core.note", properties: ["body": .string(title)]))
        }
    }

    @Test func withNothingUnsentTheAppIsNotAskedAndTheStoreIsRemoved() async throws {
        let (store, driver) = try await Self.opened()
        let asked = Mutex(0)
        let result = try await driver.signOut(store: store, using: nil) { _ in
            asked.withLock { $0 += 1 }
            return .removeStore
        }
        #expect(result == .signedOut(unsent: 0, discarded: 0, storeRemoved: true, authorization: nil))
        #expect(asked.withLock { $0 } == 0)
        #expect(!FileManager.default.fileExists(atPath: store.path))
    }

    @Test func theAppSeesEveryUnsentWriteIncludingAnEditMadeThroughTheDriver() async throws {
        let (store, driver) = try await Self.opened()
        try await Self.note("one", in: driver)
        let created = try await driver.write {
            try await $0.items.create(Draft(type: "core.note", properties: ["body": "two"]))
        }
        let id = try #require(created.itemId)
        _ = try await driver.updateAsRead(id, Edit(properties: ["body": "three"], baseVersion: 0))
        let seen = Mutex<[QueuedWrite]>([])
        _ = try await driver.signOut(store: store, using: nil) { question in
            seen.withLock { $0 = question.writes }
            return .cancel
        }
        let writes = seen.withLock { $0 }
        #expect(writes.count == 3)
        #expect(writes.filter { $0.kind == .updateItem }.count == 1)
        await driver.close()
    }

    @Test func cancelingChangesNothingAndTheDriverKeepsWorking() async throws {
        let (store, driver) = try await Self.opened()
        try await Self.note("one", in: driver)
        let result = try await driver.signOut(store: store, using: nil) { _ in .cancel }
        #expect(result == .canceled)
        #expect(FileManager.default.fileExists(atPath: store.path))
        try await Self.note("two", in: driver)
        #expect(driver.counts.unsent == 2)
        await driver.close()
    }

    @Test func removingTheStoreGivesUpTheUnsentWritesAndSaysHowMany() async throws {
        let (store, driver) = try await Self.opened()
        try await Self.note("one", in: driver)
        try await Self.note("two", in: driver)
        let result = try await driver.signOut(store: store, using: nil) { _ in .removeStore }
        #expect(result == .signedOut(unsent: 2, discarded: 0, storeRemoved: true, authorization: nil))
        #expect(!FileManager.default.fileExists(atPath: store.path))
    }

    @Test func keepingTheStoreLeavesItsUnsentWritesForTheNextSignIn() async throws {
        let (store, driver) = try await Self.opened()
        try await Self.note("one", in: driver)
        let result = try await driver.signOut(store: store, using: nil) { _ in .keepStore }
        #expect(result == .signedOut(unsent: 1, discarded: 0, storeRemoved: false, authorization: nil))
        let held = try await WorkingCopy.unsentWrites(in: store)
        #expect(held.writes.count == 1)
        try await WorkingCopy.remove(store: store, confirming: held)
    }

    @Test func sendingFirstAsksAgainAboutWhatTheServerDidNotTake() async throws {
        let (store, driver) = try await Self.opened()
        try await Self.note("one", in: driver)
        let questions = Mutex(0)
        let result = try await driver.signOut(store: store, using: nil) { _ in
            let asked = questions.withLock { count -> Int in
                count += 1
                return count
            }
            return asked == 1 ? .sendFirst : .keepStore
        }
        #expect(questions.withLock { $0 } == 2)
        #expect(result == .signedOut(unsent: 1, discarded: 0, storeRemoved: false, authorization: nil))
        try await WorkingCopy.remove(store: store, confirming: try await WorkingCopy.unsentWrites(in: store))
    }

    @Test func aWriteMadeBehindTheDriversBackAfterTheAnswerIsShownBeforeTheStoreGoes() async throws {
        let (store, driver) = try await Self.opened()
        try await Self.note("one", in: driver)
        let shown = Mutex<[Int]>([])
        let result = try await driver.signOut(store: store, using: nil) { question in
            let asked = shown.withLock { list -> Int in
                list.append(question.writes.count)
                return list.count
            }
            if asked == 1 {
                _ = try? await driver.copy.items.create(Draft(type: "core.note", properties: ["body": "unseen"]))
            }
            return .removeStore
        }
        #expect(shown.withLock { $0 } == [1, 2], "the person was not asked again about the new write")
        #expect(result == .signedOut(unsent: 2, discarded: 0, storeRemoved: true, authorization: nil))
    }

    @Test func aDriverSigningOutTakesNoNewWrite() async throws {
        let (store, driver) = try await Self.opened()
        try await Self.note("one", in: driver)
        let refused = Mutex<Bool?>(nil)
        _ = try await driver.signOut(store: store, using: nil) { _ in
            do {
                try await Self.note("late", in: driver)
                refused.withLock { $0 = false }
            } catch {
                refused.withLock { $0 = true }
            }
            return .cancel
        }
        #expect(refused.withLock { $0 } == true)
        await driver.close()
    }
}
