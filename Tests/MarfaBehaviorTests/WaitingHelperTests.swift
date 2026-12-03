#if DEBUG
import Testing

struct WaitingHelper {
    @Test func aMissedWaitEndsTheTestInsteadOfLettingItRunOn() async {
        await #expect(throws: NeverHappened.self) {
            try await eventually("a condition that never holds", within: 0.05) { false }
        }
    }

    @Test func aWaitThatIsMetReturnsAtOnce() async throws {
        try await eventually("a condition that holds", within: 0.05) { true }
    }
}
#endif
