#if DEBUG
import Testing

struct WaitingHelper {
    @Test func aMissedWaitEndsTheTestInsteadOfLettingItRunOn() async {
        await #expect(throws: NeverHappened.self) {
            try await eventually("a condition that never holds", within: 0.05) { false }
        }
    }

    @Test func aStallLongerThanTheWaitDoesNotEndIt() async throws {
        var polls = 0
        try await eventually("a condition that holds after a stall", within: 0.05) {
            polls += 1
            if polls == 1 { try await Task.sleep(for: .milliseconds(100)) }
            return polls == 2
        }
    }

    @Test func aWaitThatIsMetReturnsAtOnce() async throws {
        try await eventually("a condition that holds", within: 0.05) { true }
    }
}
#endif
