#if DEBUG
import Testing

struct WaitingHelper {
    /// A wait that is missed must stop the test: the lines after it read what the wait was for, and indexing a
    /// log that never filled is a trap that ends the whole process.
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
