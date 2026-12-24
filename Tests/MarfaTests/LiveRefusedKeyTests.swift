#if DEBUG
import Foundation
import MarfaAPI
import MarfaTestSupport
import Testing

@testable import Marfa

extension LiveWorkingCopies {
    @Suite(
        .enabled(if: Live.server != nil, "set MARFA_API_URL and MARFA_API_KEY to run against a server"),
        .timeLimit(.minutes(1)))
    struct LiveRefusedKey {
        @Test(arguments: [true, false])
        func aFilledCopyOpenedWithARevokedKeyStaysRefusedUntilAnotherKey(driven: Bool) async throws {
            let server = try #require(Live.server)
            let part = UUID().uuidString.prefix(8).lowercased()
            let made = try await server.createKey(
                NewAPIKey(
                    label: "Revoked \(part)", source: "revoked-\(part)", defaultTier: .feed,
                    typePermissions: ["core.note": .write]))
            let store = Live.store()
            let hydration = CopyHydration(types: ["core.note"], tier: .feed)
            let id = try await { () async throws -> String in
                let copy = try await WorkingCopy.open(store: store, server: server.with(key: made.secret))
                _ = try await copy.hydrate(types: hydration.types, tier: hydration.tier)
                let note = try await copy.items.create(Live.note("revoked \(part)"))
                _ = try await copy.queue.drain()
                await copy.close()
                return try #require(note.itemId)
            }()
            try await server.revoke(key: made.key.id)

            let copy = try await WorkingCopy.open(store: store, server: server.with(key: made.secret))
            let driver =
                driven
                ? CopyDriver(
                    copy: copy, hydrating: hydration, pace: ACopyDriver.pace, clock: .init(ManualClock()),
                    platform: .silent) : nil
            let updates = Updates(copy.updates())
            let tag = try await copy.tags.add("favorite", to: id)
            try await eventually("refused") { updates.connection.map(Self.refused) == true }
            // Long enough for the follow's own failure, which arrived within milliseconds of the refusal.
            try await Task.sleep(for: .seconds(1))
            _ = try? await copy.catchUp()
            _ = try? await copy.queue.drain()
            try await Task.sleep(for: .milliseconds(200))
            #expect(Self.refused(copy.lifecycle.connection), "\(copy.lifecycle.connection)")
            #expect(updates.connection.map(Self.refused) == true)

            if let driver {
                try await driver.use(server)
                try await eventually("following") { updates.connection == .following }
                try await eventually("sent") { driver.counts == .none }
            } else {
                try await copy.use(server)
                _ = try await copy.hydrate(types: hydration.types, tier: hydration.tier)
                try await eventually("following") { updates.connection == .following }
                _ = try await copy.queue.drain()
            }
            let other = try await Live.hydrated()
            #expect(try await other.items.get(id)?.tags.contains("favorite") == true, "\(tag.id) was not sent")
            await other.close()
            updates.cancel()
            await driver?.close()
            await copy.close()
        }

        private static func refused(_ connection: CopyConnection) -> Bool {
            if case .keyRefused = connection { true } else { false }
        }
    }
}
#endif
