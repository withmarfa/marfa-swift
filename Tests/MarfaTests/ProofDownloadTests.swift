import Foundation
import Synchronization
import Testing

@testable import Marfa

private final class ProofClock: Sendable {
    private let state = Mutex((now: ContinuousClock.now, waits: [Duration](), limits: [Duration]()))
    private let start: ContinuousClock.Instant
    private let oversleep: Duration

    init(oversleep: Duration = .zero) {
        start = state.withLock { $0.now }
        self.oversleep = oversleep
    }

    var waits: [Duration] { state.withLock { $0.waits } }
    // The time limit each try was given.
    var limits: [Duration] { state.withLock { $0.limits } }
    var elapsed: Duration { state.withLock { start.duration(to: $0.now) } }

    var download: ProofDownload {
        ProofDownload(
            now: { self.state.withLock { $0.now } },
            sleep: { wait in
                self.state.withLock {
                    $0.waits.append(wait)
                    $0.now += wait + self.oversleep
                }
            })
    }

    // Gives each answer in turn, then the last again, each after `taking` or the try's time limit if sooner.
    func fetch(_ answers: Result<Data, FetchFailure>..., taking: Duration = .zero) async -> Result<Data, FetchFailure> {
        await download.fetch { limit in
            state.withLock {
                $0.limits.append(limit)
                $0.now += min(taking, limit)
                return answers[min($0.limits.count, answers.count) - 1]
            }
        }
    }
}

private func failed(_ cause: FetchFailure.Cause, retryAfter: Duration? = nil) -> Result<Data, FetchFailure> {
    .failure(FetchFailure(cause: cause, reason: "\(cause)", retryAfter: retryAfter))
}

@Suite(.timeLimit(.minutes(1)))
struct ProofDownloadTests {
    private let proof = Result<Data, FetchFailure>.success(Data("proof".utf8))

    @Test(arguments: [FetchFailure.Cause.unreachable, .status(408), .status(429), .status(500), .status(503)])
    func aProofThatCouldNotBeDownloadedIsTriedThreeTimesWithAGrowingWait(_ cause: FetchFailure.Cause) async {
        let recovers = ProofClock()
        #expect(await recovers.fetch(failed(cause), proof) == proof)
        #expect(recovers.waits == [.seconds(1)])
        let never = ProofClock()
        #expect(await never.fetch(failed(cause)) == failed(cause))
        #expect(never.limits.count == 3 && never.waits == [.seconds(1), .seconds(3)])
    }

    @Test(arguments: [FetchFailure.Cause.status(404), .status(403), .status(410), .status(302), .tooLarge])
    func anAnswerThatIsNoProofIsNotTriedAgain(_ cause: FetchFailure.Cause) async {
        let clock = ProofClock()
        #expect(await clock.fetch(failed(cause), proof) == failed(cause))
        #expect(clock.limits.count == 1 && clock.waits.isEmpty)
    }

    @Test func aServerThatNeverAnswersGetsThreeTriesWithinTheBudget() async {
        let clock = ProofClock()
        _ = await clock.fetch(failed(.unreachable), taking: .seconds(3600))
        #expect(clock.limits == [.seconds(30), .seconds(30), .seconds(26)])
        #expect(clock.elapsed == .seconds(90))
    }

    @Test func noTryStartsOnceTheBudgetIsSpent() async {
        let slept = ProofClock(oversleep: .seconds(3600))
        #expect(await slept.fetch(failed(.unreachable), proof) == failed(.unreachable))
        #expect(slept.limits.count == 1 && slept.waits.count == 1)
        let slow = ProofClock()
        let busy = failed(.status(429), retryAfter: .seconds(10))
        #expect(await slow.fetch(busy, busy, proof, taking: .seconds(30)) == proof)
        #expect(slow.limits == [.seconds(30), .seconds(30), .seconds(10)])
    }

    @Test(arguments: [
        (Duration.seconds(30), [Duration.seconds(30), .seconds(30), .seconds(30)]),
        (.seconds(40), [.seconds(30), .seconds(30), .seconds(10)]), (.seconds(45), [.seconds(30), .seconds(30)]),
    ])
    func noTryIsGivenALimitOfZeroOrLessThoughEveryLookAtTheClockTakesTime(_ step: Duration, limits: [Duration]) async {
        let clock = Mutex(ContinuousClock.now)
        let given = Mutex<[Duration]>([])
        let download = ProofDownload(
            now: {
                clock.withLock { now in
                    defer { now += step }
                    return now
                }
            }, sleep: { _ in })
        let fetched = await download.fetch { limit in
            given.withLock { $0.append(limit) }
            return failed(.unreachable)
        }
        #expect(fetched == failed(.unreachable) && given.withLock { $0 } == limits)
    }

    @Test(arguments: [
        (Duration.seconds(5), [Duration.seconds(5), .seconds(5)]), (.seconds(2), [.seconds(2), .seconds(3)]),
        (.seconds(3600), [.seconds(10), .seconds(10)]), (.seconds(UInt64.max), [.seconds(10), .seconds(10)]),
        (.zero, [.seconds(1), .seconds(3)]),
    ])
    func aRetryAfterLengthensTheWaitUpToItsCap(_ retryAfter: Duration, waits: [Duration]) async {
        let clock = ProofClock()
        _ = await clock.fetch(failed(.status(429), retryAfter: retryAfter))
        #expect(clock.waits == waits)
    }

    @Test func aCancelDuringAWaitEndsAtOnceAsCanceled() async {
        let (waiting, began) = AsyncStream.makeStream(of: Void.self)
        let download = ProofDownload(sleep: { _ in
            began.yield()
            try await Task.sleep(for: .seconds(3600))
        })
        let tries = Mutex(0)
        let fetching = Task {
            await download.fetch { _ in
                tries.withLock { $0 += 1 }
                return failed(.unreachable)
            }
        }
        for await _ in waiting { break }
        fetching.cancel()
        #expect(await fetching.value == .failure(.canceled))
        #expect(tries.withLock { $0 } == 1)
    }

    @Test func aTryThatFailsBecauseItWasCanceledIsCanceledWhateverItSays() async {
        let fetching = Task {
            while !Task.isCancelled { await Task.yield() }
            return await ProofDownload().fetch { _ in failed(.status(404)) }
        }
        fetching.cancel()
        #expect(await fetching.value == .failure(.canceled))
    }
}
