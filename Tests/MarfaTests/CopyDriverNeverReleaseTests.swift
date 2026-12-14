#if DEBUG
import Foundation
import MarfaCore
import MarfaTesting
import Synchronization
import Testing

@testable import Marfa

@Suite(.timeLimit(.minutes(1)))
struct ACopyDriverNeverReleasing {
    final class Spent: Sendable {
        let rig: ACopyDriver.Rig
        let edit: Marfa.QueuedWrite
        let sends = Mutex(0)

        init(rig: ACopyDriver.Rig, edit: Marfa.QueuedWrite) {
            self.rig = rig
            self.edit = edit
        }
    }

    // An edit the server blocked on a spent key, which the driver has not released yet.
    static func spent() async throws -> Spent {
        let rig = try await ACopyDriver.rig()
        let edit = try await rig.copy.items.update(rig.id, rig.edit(["title": "B"]))
        let spent = Spent(rig: rig, edit: edit)
        rig.fake.verdict = { _ in
            spent.sends.withLock { $0 += 1 }
            return ACopyDriverStanding.spent()
        }
        _ = try await rig.copy.queue.drain()
        return spent
    }

    @Test func aNamedWriteIsNeverReleasedAndStandsBlocked() async throws {
        let spent = try await Self.spent()
        let driver = spent.rig.driver
        #expect(driver.standings(of: try await spent.rig.copy.queue.all())[spent.edit.id] == .willRelease)
        driver.neverRelease([spent.edit.id])

        let counts = await driver.sendNow()
        #expect(spent.sends.withLock { $0 } == 1, "the driver sent a named write again")
        #expect(driver.standings[spent.edit.id] == .blocked(.keySpent))
        #expect(counts == SyncCounts(stuck: 1))
        await driver.close()
    }

    // The hook runs before the release in the same round, as an app's look through the queue can.
    @Test func aWriteNamedWhileADrainRunsIsNotReleasedByThatDrain() async throws {
        let naming = Mutex<(driver: CopyDriver?, id: String?)>((nil, nil))
        let rig = try await ACopyDriver.rig(afterDrain: { _ in
            let (driver, id) = naming.withLock { $0 }
            if let driver, let id { driver.neverRelease([id]) }
        })
        let edit = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        naming.withLock { $0 = (rig.driver, edit.id) }
        let sends = Mutex(0)
        rig.fake.verdict = { _ in
            sends.withLock { $0 += 1 }
            return ACopyDriverStanding.spent()
        }

        let counts = await rig.driver.sendNow()
        #expect(sends.withLock { $0 } == 1, "the drain released a write named before its release")
        #expect(rig.driver.standings[edit.id] == .blocked(.keySpent))
        #expect(counts == SyncCounts(stuck: 1))
        naming.withLock { $0 = (nil, nil) }
        await rig.driver.close()
    }

    @Test(arguments: [false, true])
    func aNewDriverReleasesAWriteAgainUnlessTheAppNamesIt(named: Bool) async throws {
        let spent = try await Self.spent()
        let rig = spent.rig
        _ = await rig.driver.sendNow()
        #expect(spent.sends.withLock { $0 } == 2)
        #expect(rig.driver.standings[spent.edit.id] == .blocked(.keySpent))
        await rig.driver.hold()

        let next = CopyDriver(
            copy: rig.copy, hydrating: CopyHydration(types: ["*"], tier: .all),
            neverReleasing: named ? [spent.edit.id] : [], pace: ACopyDriver.pace, clock: .init(rig.clock),
            platform: .silent)
        _ = await next.sendNow()
        #expect(spent.sends.withLock { $0 } == (named ? 2 : 3))
        #expect(next.standings[spent.edit.id] == .blocked(.keySpent))
        await next.close()
    }

    @Test func aReadFromBeforeTheReleaseStandsWillRelease() async throws {
        let spent = try await Self.spent()
        let before = try await spent.rig.copy.queue.all()
        _ = await spent.rig.driver.sendNow()
        spent.rig.driver.neverRelease([spent.edit.id])
        #expect(spent.rig.driver.standings(of: before)[spent.edit.id] == .willRelease)
        let after = try await spent.rig.copy.queue.all()
        #expect(spent.rig.driver.standings(of: after)[spent.edit.id] == .blocked(.keySpent))
        await spent.rig.driver.close()
    }

    @Test func aWriteNamedAfterADrainThatFailedMovesThePublishedCountsToStuck() async throws {
        let spent = try await Self.spent()
        let writes = try await spent.rig.copy.queue.all().map(\.core)
        await spent.rig.driver.close()
        let core = FakeCore.writer()
        core.state.withLock {
            $0.queued = writes
            $0.drainFails = ACopyDriverHydrating.offline
        }
        let rig = ACopyDriverHydrating.rig(core)
        let id = spent.edit.id
        #expect(await rig.driver.sendNow() == SyncCounts(unsent: 1))
        #expect(rig.driver.standings[id] == .willRelease)

        let changes = rig.driver.countChanges()
        rig.driver.neverRelease([id])
        try await eventually("the counts moved to stuck", within: 5) { rig.driver.counts.stuck == 1 }
        var shown = changes.makeAsyncIterator()
        #expect(await shown.next() == SyncCounts(stuck: 1))
        #expect(rig.driver.counts == SyncCounts(stuck: 1))
        #expect(rig.driver.standings[id] == .blocked(.keySpent))
        await rig.driver.close()
    }

    @Test func theSignOutDrainDoesNotReleaseANamedWrite() async throws {
        let spent = try await Self.spent()
        let driver = spent.rig.driver
        driver.neverRelease([spent.edit.id])
        let asked = Mutex<[CopyDriver.SignOutQuestion]>([])
        _ = try await driver.signOut(store: ACopyDriverAskingBeforeSigningOut.store, using: nil) { question in
            let count = asked.withLock { list -> Int in
                list.append(question)
                return list.count
            }
            return count == 1 ? .sendFirst : .cancel
        }
        #expect(spent.sends.withLock { $0 } == 1, "the sign-out drain released a named write")
        let shown = try #require(asked.withLock { $0 }.last)
        #expect(driver.standings(of: shown.writes)[spent.edit.id] == .blocked(.keySpent))
        await driver.close()
    }
}

extension ACopyDriverHydrating {
    @Test(arguments: [false, true])
    func aDrainThatFailsReleasesNothing(fails: Bool) async throws {
        let spent = try await ACopyDriverNeverReleasing.spent()
        let writes = try await spent.rig.copy.queue.all().map(\.core)
        await spent.rig.driver.close()
        let core = FakeCore.writer()
        core.state.withLock {
            $0.queued = writes
            $0.drainFails = fails ? Self.offline : nil
        }
        let rig = Self.rig(core)
        _ = await rig.driver.sendNow()
        #expect(core.state.withLock { $0.releases } == (fails ? [] : [spent.edit.id]))
        await rig.driver.close()
    }
}
#endif
