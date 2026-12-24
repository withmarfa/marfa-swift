import Foundation
import MarfaAPI
import MarfaTestSupport
import Testing

@testable import Marfa

extension LiveWorkingCopies {
    @Suite(
        .enabled(if: Live.server != nil, "set MARFA_API_URL and MARFA_API_KEY to run against a server"),
        .timeLimit(.minutes(1)))
    struct LiveWriteStanding {
        private func standings(_ copy: WorkingCopy) async throws -> ([QueuedWrite], [String: WriteStanding]) {
            let queue = try await copy.queue.all()
            return (queue, WriteStanding.of(queue, released: []))
        }

        private func narrowKey(_ server: Server) async throws -> (
            id: String, server: Server
        ) {
            let part = UUID().uuidString.prefix(8).lowercased()
            let made = try await server.createKey(
                NewAPIKey(
                    label: "Standing \(part)", source: "standing-\(part)", defaultTier: .feed,
                    typePermissions: ["core.note": .read]))
            return (made.key.id, server.with(key: made.secret))
        }

        @Test func writesUnderARefusedKeyWaitForASignInAndNeitherIsStuck() async throws {
            let store = Live.store()
            let id = try await { () async throws -> String in
                let copy = try await Live.hydrated(store)
                let note = try await copy.items.create(Live.note("standing \(UUID())"))
                _ = try await copy.queue.drain()
                return try #require(note.itemId)
            }()
            let refused = try await WorkingCopy.open(
                store: store, server: try #require(Live.server).with(key: "mk_not_a_key"))
            _ = try await refused.tags.add("favorite", to: id)
            _ = try await refused.tags.add("pinned", to: id)
            _ = try await refused.queue.drain()

            let (queue, standing) = try await standings(refused)
            #expect(standing.count == 2 && standing.values.allSatisfy { $0 == .waitsForSignIn }, "\(standing)")
            #expect(SyncCounts(counting: queue, by: standing) == SyncCounts(unsent: 2))
        }

        @Test func aDriverWhoseFollowMeetsARefusedKeyHoldsItsWritesForASignInUntilTheAppGivesAGoodKey() async throws {
            let server = try #require(Live.server)
            let store = Live.store()
            let id = try await { () async throws -> String in
                let copy = try await Live.hydrated(store)
                let note = try await copy.items.create(Live.note("driver standing \(UUID())"))
                _ = try await copy.queue.drain()
                await copy.close()
                return try #require(note.itemId)
            }()
            let refused = try await WorkingCopy.open(store: store, server: server.with(key: "mk_not_a_key"))
            let driver = CopyDriver(
                copy: refused, hydrating: CopyHydration(types: ["core.note"], tier: .feed), pace: ACopyDriver.pace,
                clock: .init(ManualClock()), platform: .silent)
            let tag = try await driver.write { try await $0.tags.add("favorite", to: id) }
            try await eventually("the write waits for a sign-in") { driver.standings[tag.id] == .waitsForSignIn }
            #expect(driver.counts == SyncCounts(unsent: 1))

            try await driver.use(server)
            try await eventually("the new key sent it") { driver.counts == .none }
            #expect(driver.standings.isEmpty)
            await driver.close()
        }

        @Test func aWriteTheKeyHasNoPermissionForNeedsItAndIsStuck() async throws {
            let server = try #require(Live.server)
            let narrow = try await narrowKey(server)
            let copy = try await WorkingCopy.open(store: Live.store(), server: narrow.server)
            do {
                _ = try await copy.hydrate(types: ["core.note"], tier: .feed)
                let create = try await copy.items.create(Live.note("no permission"))
                _ = try await copy.queue.drain()

                let (queue, standing) = try await standings(copy)
                #expect(
                    standing[create.id] == .needsPermission(MissingGrant(kind: .type, name: "core.note", level: .write))
                )
                #expect(SyncCounts(counting: queue, by: standing) == SyncCounts(stuck: 1))
            } catch {
                try? await server.revoke(key: narrow.id)
                throw error
            }
            try await server.revoke(key: narrow.id)
        }

        @Test func createsNamingASourceTheKeyDoesNotClaimNeedTheOwnerAndAreStuck() async throws {
            let server = try #require(Live.server)
            let part = UUID().uuidString.prefix(8).lowercased()
            let made = try await server.createKey(
                NewAPIKey(
                    label: "Unclaimed \(part)", source: "standing-\(part)", defaultTier: .feed,
                    typePermissions: ["core.note": .write]))
            let copy = try await WorkingCopy.open(store: Live.store(), server: server.with(key: made.secret))
            do {
                _ = try await copy.hydrate(types: ["core.note"], tier: .feed)
                func named(_ source: String) -> Draft {
                    var draft = Live.note("source \(source)")
                    draft.source = source
                    return draft
                }
                let first = try await copy.items.create(named("elsewhere-\(part)"))
                let second = try await copy.items.create(named("elsewhere-\(part)"))
                let other = try await copy.items.create(named("another-\(part)"))
                let own = try await copy.items.create(Live.note("own source"))
                _ = try await copy.queue.drain()

                let (queue, standing) = try await standings(copy)
                #expect(standing[first.id] == .sourceUnclaimed("elsewhere-\(part)"), "\(queue.map(\.verdict))")
                #expect(standing[second.id] == .sourceUnclaimed("elsewhere-\(part)"), "\(queue.map(\.verdict))")
                #expect(standing[other.id] != nil && standing[own.id] == nil, "the key's own source was sent")
                #expect(standing[first.id]?.willBeSent == false)
            } catch {
                try? await server.revoke(key: made.key.id)
                throw error
            }
            try await server.revoke(key: made.key.id)
        }
    }
}
