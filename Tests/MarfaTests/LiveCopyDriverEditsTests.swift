import Foundation
import MarfaTestSupport
import Testing

@testable import Marfa

extension LiveWorkingCopies {
    @Suite(
        .enabled(if: Live.server != nil, "set MARFA_API_URL and MARFA_API_KEY to run against a server"),
        .timeLimit(.minutes(2)))
    struct LiveCopyDriverEdits {
        static func driver(over copy: WorkingCopy) -> CopyDriver {
            CopyDriver(
                copy: copy, hydrating: CopyHydration(types: ["core.note"], tier: .feed), pace: ACopyDriver.pace,
                clock: .init(ManualClock()), platform: .silent)
        }

        // The person types on at the version the copy held when the first edit was made, while the first edit's drain
        // is in flight. The second edit has to land on the first, not become a conflicted copy.
        @Test func aSecondEditMadeWhileTheFirstIsBeingSentEndsWithTheSecondTextAndNoConflictedCopy() async throws {
            let copy = try await Live.hydrated(Live.store())
            let driver = Self.driver(over: copy)
            for round in 1...5 {
                let created = try await driver.write {
                    try await $0.items.create(Live.note("typing \(round) \(UUID())"))
                }
                let id = try #require(created.itemId)
                await driver.sendNow()
                let version = try #require(try await copy.items.get(id)).version

                // Kept, so the driver does not clear the answers this test reads.
                let first = try await driver.writeKeepingAnswer {
                    try await $0.items.update(id, Edit(properties: ["body": "a"], baseVersion: version))
                }
                let sending = Task { await driver.sendNow() }
                let second = try await driver.writeKeepingAnswer {
                    try await $0.items.updateAsRead(id, Edit(properties: ["body": "ab"], baseVersion: version))
                }
                await sending.value
                await driver.sendNow()
                await driver.catchUpNow()

                let item = try #require(try await copy.items.get(id))
                #expect(item.properties["body"] == "ab", "round \(round): the second text was lost")
                let updates = try await copy.queue.all().filter { $0.itemId == id && $0.kind == .updateItem }
                #expect(
                    updates.allSatisfy { write in
                        if case .conflicted? = write.verdict { return false }
                        return write.verdict != nil
                    },
                    "round \(round): a write was conflicted or unanswered: \(updates.map { String(describing: $0.verdict) })"
                )
                #expect(Set(updates.map(\.id)) == [first.id, second.id])
                await driver.stopKeepingAnswers(for: [first.id, second.id])
            }
            await driver.close()
        }

        @Test func anAcceptedWriteLeavesTheQueueAndAKeptOneStaysUntilItIsNoLongerKept() async throws {
            let copy = try await Live.hydrated(Live.store())
            let driver = Self.driver(over: copy)
            let created = try await driver.write { try await $0.items.create(Live.note("cleared \(UUID())")) }
            let id = try #require(created.itemId)
            await driver.sendNow()
            let version = try #require(try await copy.items.get(id)).version
            let kept = try await driver.writeKeepingAnswer {
                try await $0.items.update(id, Edit(properties: ["body": "kept"], baseVersion: version))
            }
            await driver.sendNow()
            let queue = try await copy.queue.all()
            #expect(queue.map(\.id) == [kept.id])
            #expect(queue.first?.verdict == .accepted)
            #expect(driver.counts == SyncCounts.none)
            await driver.stopKeepingAnswers(for: [kept.id])
            #expect(try await copy.queue.all().isEmpty)
            await driver.close()
        }

        @Test func anEditMadeAfterTheAnswerOnTheRefreshedVersionEndsWithItsText() async throws {
            let copy = try await Live.hydrated(Live.store())
            let driver = Self.driver(over: copy)
            let created = try await driver.write { try await $0.items.create(Live.note("after \(UUID())")) }
            let id = try #require(created.itemId)
            await driver.sendNow()
            var version = try #require(try await copy.items.get(id)).version
            _ = try await driver.update(id, Edit(properties: ["body": "a"], baseVersion: version))
            await driver.sendNow()
            await driver.catchUpNow()
            version = try #require(try await copy.items.get(id)).version
            _ = try await driver.update(id, Edit(properties: ["body": "ab"], baseVersion: version))
            await driver.sendNow()
            await driver.catchUpNow()
            #expect(try await copy.items.get(id)?.properties["body"] == "ab")
            await driver.close()
        }
    }
}
