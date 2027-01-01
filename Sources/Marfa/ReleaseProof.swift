import CryptoKit
import Foundation
package import MarfaCore

package func sha256Hex(of data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

package typealias ProvenFile = MarfaCore.ProvenFile

package struct ProofRefusal: Error, Sendable, Hashable {
    package let reason: String
    // Whether the core could not check the proof, which says nothing of whether it holds.
    package let isOutdated: Bool

    package init(reason: String, isOutdated: Bool = false) {
        self.reason = reason
        self.isOutdated = isOutdated
    }
}

// The files `proof` names, once it holds for `file` at `sha256` in release `version` of `source`.
package func provenFiles(_ source: ReleaseSource, version: String, proof: Data, file: String, sha256: String)
    throws(ProofRefusal) -> [ProvenFile]
{
    do {
        return try releaseProof(source: source, version: version, bundle: proof, file: file, sha256: sha256)
    } catch ProofError.Refused(let reason) {
        throw ProofRefusal(reason: reason)
    } catch ProofError.Outdated(let reason) {
        throw ProofRefusal(reason: reason, isOutdated: true)
    } catch ProofError.Fault(let message) {
        throw ProofRefusal(reason: "The release's proof could not be checked: \(message)")
    } catch {
        throw ProofRefusal(reason: "The release's proof could not be checked: \(error)")
    }
}

package struct FetchFailure: Error, Sendable, Hashable {
    package enum Cause: Sendable, Hashable {
        case canceled
        case unreachable
        case status(Int)
        case tooLarge
    }

    package let cause: Cause
    package let reason: String
    package let retryAfter: Duration?

    package init(cause: Cause, reason: String, retryAfter: Duration? = nil) {
        self.cause = cause
        self.reason = reason
        self.retryAfter = retryAfter
    }

    package init(answer: HTTPURLResponse, reason: String) {
        let wait = retryAfterSeconds(
            answer.value(forHTTPHeaderField: "Retry-After"), date: answer.value(forHTTPHeaderField: "Date"))
        self.init(cause: .status(answer.statusCode), reason: reason, retryAfter: wait.map { .seconds($0) })
    }

    package init(_ error: any Error, reason: String) {
        let canceled = error is CancellationError || (error as? URLError)?.code == .cancelled
        self = canceled ? .canceled : FetchFailure(cause: .unreachable, reason: reason)
    }

    package static let canceled = FetchFailure(cause: .canceled, reason: "The download was canceled.")

    // Whether the server or the network could not answer, rather than answering that there is nothing to use.
    package var isUnavailable: Bool {
        switch cause {
        case .unreachable, .status(408), .status(429), .status(500...599): true
        case .canceled, .status, .tooLarge: false
        }
    }
}

// How every release's proof is downloaded: up to three tries, all within one budget.
package struct ProofDownload: Sendable {
    package static let sizeLimit = 4 << 20
    static let budget = Duration.seconds(90)
    // A server that accepts and never answers still leaves room in the budget for all three tries.
    static let tryLimit = Duration.seconds(30)
    static let waits = [Duration.seconds(1), .seconds(3)]
    static let longestWait = Duration.seconds(10)

    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (Duration) async throws -> Void

    package init(
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.now = now
        self.sleep = sleep
    }

    // `attempt` downloads the proof once, within the time limit it is given.
    package func fetch(_ attempt: (Duration) async -> Result<Data, FetchFailure>) async -> Result<Data, FetchFailure> {
        var left = Self.budget
        let deadline = now() + left
        var waits = Self.waits[...]
        while true {
            let fetched = await attempt(min(Self.tryLimit, left))
            guard case .failure(let failure) = fetched else { return fetched }
            if Task.isCancelled { return .failure(.canceled) }
            guard failure.isUnavailable, let wait = waits.popFirst() else { return fetched }
            let pause = max(wait, min(failure.retryAfter ?? .zero, Self.longestWait))
            do { try await sleep(pause) } catch { return .failure(.canceled) }
            // The Mac can sleep through the wait.
            left = now().duration(to: deadline)
            guard left > .zero else { return fetched }
        }
    }
}
