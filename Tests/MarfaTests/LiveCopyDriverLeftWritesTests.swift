#if DEBUG
import Foundation
import MarfaTestSupport
import Testing

@testable import Marfa

extension LiveWorkingCopies {
    @Suite(
        .enabled(if: Live.server != nil, "set MARFA_API_URL and MARFA_API_KEY to run against a server"),
        .timeLimit(.minutes(1)))
    struct LiveLeftWrites {
        @Test func aWriteADriverClosedOverIsSentByTheNextWithNoOtherCall() async throws {
            let server = try #require(Live.server)
            let store = Live.store()
            let hydration = CopyHydration(types: ["core.note"], tier: .feed)
            // A manual clock never advanced, so the first driver closes inside its drain delay.
            func driver(_ copy: WorkingCopy) -> CopyDriver {
                CopyDriver(
                    copy: copy, hydrating: hydration, pace: ACopyDriver.pace, clock: .init(ManualClock()),
                    platform: .silent)
            }
            let first = driver(try await Live.hydrated(store))
            let title = "left \(UUID())"
            let made = try await first.write { try await $0.items.create(Live.note(title)) }
            await first.close()

            let copy = try await WorkingCopy.open(store: store, server: server)
            #expect(try await copy.queue.all().map(\.verdict) == [nil], "the first driver sent it")
            let next = driver(copy)
            try await eventually("sent") { try await copy.queue.all().isEmpty }
            let other = try await Live.hydrated()
            #expect(try await other.items.get(try #require(made.itemId))?.properties["title"] == .string(title))
            await other.close()
            await next.close()
        }
    }
}
#endif
