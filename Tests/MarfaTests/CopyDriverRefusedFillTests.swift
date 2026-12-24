import Foundation
import MarfaCore
import Testing

@testable import Marfa

extension ACopyDriverHydrating {
    static let unauthorized = MarfaCore.MarfaError.Unauthorized(code: "unauthorized", message: "no", server: nil)

    // When the new key arrives, for a driver whose fill the old key is refused in while the driver is being held.
    enum KeyArrival: CaseIterable {
        case beforeTheHold, beforeTheRefusal, beforeTheResume, afterTheResume
    }

    @Test(arguments: KeyArrival.allCases, [true, false])
    func aFillRefusedAroundAHoldHoldsNoNewKeyBack(arrival: KeyArrival, whole: Bool) async throws {
        for viaDriver in [true, false] {
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            let old = Self.needing()
            old.state.withLock {
                $0.hydrateGate = gate
                $0.hydrateFails = Self.unauthorized
            }
            let writes = try await Self.unanswered()
            let new = whole ? FakeCore.writer() : Self.needing()
            new.state.withLock {
                $0.queued = writes
                $0.drainRefusedUntilWhole = true
                if !whole { $0.catchUpFails = .NoCursor(message: "no cursor") }
            }
            let rig = Self.rig(old, holder: CoreHolder(old, reopen: { _ in new }))
            try await eventually("filling") { old.state.withLock { $0.hydrateGated } }

            @Sendable func use() async throws {
                if viaDriver {
                    try await rig.driver.use(.stub("new-key"))
                } else {
                    try await rig.copy.use(.stub("new-key"))
                }
            }
            func beginUse() async throws -> Task<Void, any Error> {
                let using = Task { try await use() }
                try await eventually("the change began") { rig.copy.lifecycle.keyEpoch == -1 }
                return using
            }

            var using: Task<Void, any Error>?
            if arrival == .beforeTheHold { using = try await beginUse() }
            let holding = Task { await rig.driver.hold() }
            try await eventually("let go") { rig.copy.feed.count == 0 }
            if arrival == .beforeTheRefusal { using = try await beginUse() }
            gate.signal()
            await holding.value
            try await using?.value
            if arrival == .beforeTheResume { try await use() }
            rig.driver.resume()
            if arrival == .afterTheResume {
                try await eventually("told of the refused key") {
                    if case .keyRefused = rig.copy.lifecycle.connection { true } else { false }
                }
                try await Task.sleep(for: .milliseconds(100))
                #expect(rig.hydrations == 1, "filled again with the refused key")
                #expect(rig.sent == 0)
                try await use()
            }

            try await eventually("following with the new key") { rig.copy.lifecycle.connection == .following }
            try await eventually("sent with the new key") { new.state.withLock { $0.drainsSent } > 0 }
            if !whole { #expect(new.state.withLock { $0.hydrations.count } == 1) }
            try await eventually("standing to be sent") {
                rig.driver.standings.count == writes.count
                    && !rig.driver.standings.values.contains(.waitsForSignIn)
            }
            await rig.driver.close()
        }
    }

    // The app's own sequence keeps the copy following, so the driver hears `.following` both before and after.
    @Test func aDriverThatOnlyEverHearsFollowingSendsWithTheNewKey() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let old = FakeCore.writer()
        let writes = try await Self.unanswered()
        let new = FakeCore.writer()
        new.state.withLock { $0.queued = writes }
        let rig = Self.rig(old, holder: CoreHolder(old, reopen: { _ in new }))
        let updates = Updates(rig.copy.updates())
        try await eventually("following") { updates.connection == .following }
        try await eventually("the driver read the queue") { old.state.withLock { $0.catchUps } == 1 }
        old.state.withLock {
            $0.hydrateGate = gate
            $0.hydrateFails = Self.unauthorized
        }
        let filling = Task { try await rig.driver.hydrate(Self.hydration) }
        try await eventually("filling") { old.state.withLock { $0.hydrateGated } }
        let holding = Task { await rig.driver.hold() }
        // Nothing tells that the driver let its sequence go while the app's own stands.
        try await Task.sleep(for: .milliseconds(100))
        gate.signal()
        await holding.value
        await #expect(throws: Marfa.MarfaError.self) { try await filling.value }
        try await rig.copy.use(.stub("new-key"))
        try await eventually("following with the new key") { updates.connection == .following }

        rig.driver.resume()

        try await eventually("sent with the new key") { new.state.withLock { $0.drainsSent } > 0 }
        updates.cancel()
        await rig.driver.close()
    }
}
