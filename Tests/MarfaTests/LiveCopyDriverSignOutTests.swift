import Foundation
import MarfaTestSupport
import Synchronization
import Testing

@testable import Marfa

extension LiveWorkingCopies {
    @Suite(
        .enabled(if: Live.server != nil, "set MARFA_API_URL and MARFA_API_KEY to run against a server"),
        .timeLimit(.minutes(1)))
    struct LiveCopyDriverSignOut {
        static func driver(over store: URL) async throws -> CopyDriver {
            let copy = try await Live.hydrated(store)
            return CopyDriver(
                copy: copy, hydrating: CopyHydration(types: ["core.note"], tier: .feed), pace: ACopyDriver.pace,
                clock: .init(ManualClock()), platform: .silent)
        }

        @Test func anUnsentWriteIsListedCanceledAndThenRemovedWithConfirmation() async throws {
            let store = Live.store()
            let driver = try await Self.driver(over: store)
            let title = "unsent \(UUID())"
            _ = try await driver.write { try await $0.items.create(Live.note(title)) }

            let shown = Mutex<[QueuedWrite]>([])
            let canceled = try await driver.signOut(store: store, using: nil) { question in
                shown.withLock { $0 = question.writes }
                return .cancel
            }
            #expect(canceled == .canceled)
            #expect(shown.withLock { $0 }.map(\.kind) == [.createItem], "the unsent create was not listed")
            #expect(FileManager.default.fileExists(atPath: store.path))
            let itemId = try #require(shown.withLock { $0 }.first?.itemId)
            try await eventually("canceling sent the create at once") { driver.counts.unsent == 0 }
            #expect(driver.counts.stuck == 0, "the server did not take the create")

            // The manual clock never moves, so this edit stays unsent until the sign-out removes it.
            let held = try #require(try await driver.item(itemId)).version
            _ = try await driver.updateAsRead(itemId, Edit(properties: ["body": "still running"], baseVersion: held))
            let removed = try await driver.signOut(store: store, using: nil) { question in
                shown.withLock { $0 = question.writes }
                return .removeStore
            }
            #expect(shown.withLock { $0 }.map(\.kind) == [.updateItem], "the unsent edit was not listed")
            #expect(removed == .signedOut(unsent: 1, discarded: 0, storeRemoved: true, authorization: nil))
            #expect(!FileManager.default.fileExists(atPath: store.path))
        }

        @Test func sendingFirstLetsTheServerTakeTheWriteSoNothingIsLostOrAsked() async throws {
            let store = Live.store()
            let driver = try await Self.driver(over: store)
            _ = try await driver.write { try await $0.items.create(Live.note("sent first \(UUID())")) }
            let asked = Mutex(0)
            let result = try await driver.signOut(store: store, using: nil) { _ in
                let count = asked.withLock { value -> Int in
                    value += 1
                    return value
                }
                return count == 1 ? .sendFirst : .removeStore
            }
            #expect(asked.withLock { $0 } == 1)
            #expect(result == .signedOut(unsent: 0, discarded: 0, storeRemoved: true, authorization: nil))
        }
    }
}
