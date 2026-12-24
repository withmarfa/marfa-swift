import Foundation
import MarfaCore
import MarfaTestSupport
import Synchronization
import Testing

@testable import Marfa

@Suite(.timeLimit(.minutes(1)))
struct ARefusedKeyStands {
    static let ended = MarfaCore.MarfaError.CopyExpired(
        reason: "credential_ended", message: "the key was refused", server: nil)
    // What the core's stream and calls say of the copy the refusal expired, asking the server nothing.
    static let expired = MarfaCore.MarfaError.CopyExpired(reason: "reach_invalid", message: "expired", server: nil)

    enum Failing: CaseIterable {
        case stream, catchUp, hydration, drain

        func callAsFunction(_ core: FakeCore, _ copy: WorkingCopy) async throws {
            switch self {
            case .stream:
                await core.fail(0, with: ARefusedKeyStands.expired)
            case .catchUp:
                core.state.withLock { $0.catchUpFails = ARefusedKeyStands.expired }
                _ = try? await copy.catchUp()
            case .hydration:
                core.state.withLock { $0.hydrateFails = ARefusedKeyStands.expired }
                _ = try? await copy.hydrate(types: ["*"], tier: .all)
            case .drain:
                core.state.withLock { $0.drainFails = ARefusedKeyStands.expired }
                _ = try? await copy.queue.drain()
            }
        }
    }

    @Test(arguments: Failing.allCases, [true, false])
    func noLaterFailureReplacesARefusedKey(failing: Failing, refused: Bool) async throws {
        let core = FakeCore.writer()
        let copy = ALifecycle.copy(core, ManualClock())
        let updates = Updates(copy.updates())
        try await eventually("following") { updates.connection == .following }
        if refused {
            core.state.withLock { $0.catchUpFails = Self.ended }
            _ = try? await copy.catchUp()
            try await eventually("refused") { updates.connection == .keyRefused(.init(Self.ended)) }
        }

        try await failing(core, copy)

        if refused {
            try await Task.sleep(for: .milliseconds(100))
            #expect(updates.connection == .keyRefused(.init(Self.ended)))
            #expect(copy.lifecycle.connection == .keyRefused(.init(Self.ended)))
        } else {
            // The witness: the same failure moves a copy whose key was not refused.
            try await eventually("needs hydration") { updates.connection == .needsHydration(.init(Self.expired)) }
        }
        await copy.close()
    }

    static func refusedCopy(reopen: @escaping @Sendable () throws -> FakeCore) async throws -> (FakeCore, WorkingCopy) {
        let core = FakeCore.writer()
        core.state.withLock { $0.catchUpFails = Self.ended }
        let copy = WorkingCopy(
            holder: CoreHolder(core, reopen: { _ in try reopen() }), hasServer: true,
            syncPace: .tellingAtOnce, refillClock: .init(ManualClock()))
        return (core, copy)
    }

    @Test func aRefusedKeyOutlivesTheSequencesUntilAnotherKey() async throws {
        let new = FakeCore.writer()
        let (old, copy) = try await Self.refusedCopy { new }
        let first = Updates(copy.updates())
        try await eventually("refused") { first.connection == .keyRefused(.init(Self.ended)) }
        first.cancel()
        try await eventually("the follow was let go") { copy.feed.count == 0 }

        let again = Updates(copy.updates())
        try await eventually("still refused") { again.connection == .keyRefused(.init(Self.ended)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(ALifecycle.catchUps(old) == 1, "the refused key was tried again")
        #expect(again.connection == .keyRefused(.init(Self.ended)))

        try await copy.use(.stub("new-key"))
        try await eventually("following with the new key") { again.connection == .following }
        await copy.close()
    }

    @Test func aKeyGivenWhileNoSequenceIsHeldLiftsTheRefusal() async throws {
        let new = FakeCore.writer()
        let (_, copy) = try await Self.refusedCopy { new }
        let first = Updates(copy.updates())
        try await eventually("refused") { first.connection == .keyRefused(.init(Self.ended)) }
        first.cancel()
        try await eventually("the follow was let go") { copy.feed.count == 0 }

        try await copy.use(.stub("new-key"))
        let again = Updates(copy.updates())
        try await eventually("following with the new key") { again.connection == .following }
        await copy.close()
    }

    @Test func aKeyThatCouldNotBeTakenLeavesTheRefusalStanding() async throws {
        // A holder with no way to reopen its core refuses the change and keeps the old one.
        let old = FakeCore.writer()
        old.state.withLock { $0.catchUpFails = Self.ended }
        let copy = ALifecycle.copy(old, ManualClock())
        let updates = Updates(copy.updates())
        try await eventually("refused") { updates.connection == .keyRefused(.init(Self.ended)) }

        await #expect(throws: (any Error).self) { try await copy.use(.stub("new-key")) }

        try await Task.sleep(for: .milliseconds(100))
        #expect(copy.lifecycle.connection == .keyRefused(.init(Self.ended)))
        #expect(ALifecycle.catchUps(old) == 1, "the refused key was tried again")
        await copy.close()
    }
}

extension ACopyDriverHydrating {
    @Test func aDriverHeldAndResumedWithARefusedKeyDoesNotFillAgain() async throws {
        let core = FakeCore.writer()
        core.state.withLock { $0.catchUpFails = ARefusedKeyStands.ended }
        let rig = Self.rig(core)
        try await eventually("refused") { rig.copy.lifecycle.connection == .keyRefused(.init(ARefusedKeyStands.ended)) }
        core.state.withLock { $0.hydration = .expired }

        await rig.driver.hold()
        rig.driver.resume()

        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.hydrations == 0)
        #expect(rig.copy.lifecycle.connection == .keyRefused(.init(ARefusedKeyStands.ended)))
        await rig.driver.close()
    }

    @Test func aFillRefusedUnderTheOldKeyDoesNotHoldTheNewOneBack() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let old = Self.needing()
        old.state.withLock {
            $0.hydrateGate = gate
            $0.hydrateFails = .Unauthorized(code: "unauthorized", message: "no", server: nil)
        }
        let new = Self.needing()
        new.state.withLock { $0.catchUpFails = .NoCursor(message: "no cursor") }
        let rig = Self.rig(old, holder: CoreHolder(old, reopen: { _ in new }))
        try await eventually("filling") { old.state.withLock { $0.hydrateGated } }

        // Through the copy, so nothing but the driver's own reading of the fill lifts a hold.
        let changing = Task { try await rig.copy.use(.stub("new-key")) }
        try await eventually("the change began") { rig.copy.lifecycle.keyEpoch == -1 }
        gate.signal()
        try await changing.value

        try await eventually("filled with the new key") { new.state.withLock { $0.hydration == .complete } }
        await rig.driver.close()
    }
}
