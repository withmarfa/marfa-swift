import Foundation
import Marfa
import MarfaTypes

typealias Transfer = Components.Schemas.Transfer

// Starts a transfer once and follows it by id. A dropped or refused poll is read again and never starts the transfer
// again, and every error after the start carries the id.
struct TransferRun: Sendable {
    static let firstWait = Duration.milliseconds(100)
    static let longestWait = Duration.milliseconds(1500)
    static let retryFor = Duration.seconds(120)
    static let ended: Set<Components.Schemas.TransferPhase> = [.completed, .failed, .canceled, .expired]

    let client: Client
    let sleep: @Sendable (Duration) async throws -> Void
    let onUpdate: TransferUpdate?

    // MARK: Requests

    func start(_ request: Components.Schemas.TransferRequest) async throws -> Transfer {
        let key = "marfa-swift-transfer-\(UUID().uuidString.lowercased())"
        let transfer = try await patiently {
            try await answer("createTransfer") {
                try await client.createTransfer(
                    .init(headers: .init(idempotencyKey: key), body: .json(request))
                ).accepted.body.json
            }
        }
        onUpdate?(transfer)
        return transfer
    }

    func read(_ id: String) async throws -> Transfer {
        try await patiently {
            try await answer("getTransfer") {
                try await client.getTransfer(.init(path: .init(id: id))).ok.body.json
            }
        }
    }

    func cancel(_ id: String) async throws -> Transfer {
        try await patiently {
            try await answer("cancelTransfer") {
                try await client.cancelTransfer(.init(path: .init(id: id))).ok.body.json
            }
        }
    }

    // A confirm whose answer was lost is sent again only while the transfer still reads as previewed, so the write is
    // never asked for twice.
    func confirm(_ id: String) async throws {
        var patience = Patience()
        while true {
            do throws(MarfaError) {
                let confirmed = try await answer("confirmTransfer") {
                    try await client.confirmTransfer(.init(path: .init(id: id))).accepted.body.json
                }
                onUpdate?(confirmed)
                return
            } catch {
                if Task.isCancelled { throw CancellationError() }
                try await waitOut(&patience, after: error)
            }
            if try await read(id).phase != .previewed { return }
        }
    }

    // MARK: Following

    // Follows the transfer to its end and returns it only when it ended `completed`.
    func finish(_ id: String) async throws -> Transfer {
        let ended = try await follow(id)
        guard ended.phase == .completed else { throw TransferFailure(ending: ended) }
        return ended
    }

    // Reads the transfer until `reached` holds or it ends. A canceled task cancels the transfer once, whether it was
    // waiting or had a request in flight.
    func follow(
        _ id: String, until reached: @Sendable (Transfer) -> Bool = { _ in false }
    ) async throws -> Transfer {
        var wait = Self.firstWait
        while true {
            let transfer: Transfer
            do {
                if Task.isCancelled { throw CancellationError() }
                transfer = try await read(id)
                onUpdate?(transfer)
                if reached(transfer) || Self.ended.contains(transfer.phase) { return transfer }
                try await sleep(wait)
            } catch is CancellationError {
                await cancelOnce(id)
                throw CancellationError()
            } catch let error as MarfaError {
                throw TransferFailure(request: error, id: id)
            }
            wait = min(wait * 2, Self.longestWait)
        }
    }

    // One try, in a task of its own so the cancellation of the caller does not stop it.
    func cancelOnce(_ id: String) async {
        let run = self
        await Task.detached { _ = try? await run.client.cancelTransfer(.init(path: .init(id: id))) }.value
    }

    // MARK: Waiting out failures

    private func patiently<T: Sendable>(_ send: () async throws -> T) async throws -> T {
        var patience = Patience()
        while true {
            do {
                return try await send()
            } catch let error as MarfaError {
                if Task.isCancelled { throw CancellationError() }
                try await waitOut(&patience, after: error)
            }
        }
    }

    private func waitOut(_ patience: inout Patience, after error: MarfaError) async throws {
        guard let wait = patience.wait(after: error) else { throw error }
        try await sleep(wait)
    }
}

struct Patience {
    private var firstFailure: ContinuousClock.Instant?
    private var backoff = TransferRun.firstWait

    // How long to wait before sending the request again, or `nil` when another send would fare no better: a refusal,
    // a wait the server asked for that is longer than what is left of the budget, or a budget that has run out.
    mutating func wait(after error: MarfaError) -> Duration? {
        guard let asked = Self.retry(error) else { return nil }
        let since = firstFailure ?? .now
        firstFailure = since
        let left = TransferRun.retryFor - (.now - since)
        guard left > .zero else { return nil }
        let wait: Duration
        if let asked, asked > 0 {
            let requested = Duration.seconds(Int64(clamping: asked))
            guard requested <= left else { return nil }
            wait = requested
        } else {
            wait = min(backoff, left)
        }
        backoff = min(backoff * 2, TransferRun.longestWait)
        return wait
    }

    // `nil` is a failure that is never sent again; a value is how many seconds the server asked for, `nil` for none.
    private static func retry(_ error: MarfaError) -> UInt64?? {
        switch error {
        case .network, .noConnection, .decoding: .some(nil)
        case .rateLimited(_, _, let seconds, let server): .some(seconds ?? server?.retryAfterSeconds)
        case .server(let status, _, _, _, let server) where waits(status): .some(server?.retryAfterSeconds)
        case .unnamed(let status, _, let server) where waits(status): .some(server?.retryAfterSeconds)
        default: nil
        }
    }

    private static func waits(_ status: UInt16) -> Bool { [408, 429, 502, 503, 504].contains(status) }
}

extension TransferFailure {
    init(request cause: MarfaError, id: String) {
        self.init(
            id: id, kind: .request, code: "request_failed", message: cause.message, cause: cause, transfer: nil)
    }

    init(ending transfer: Transfer) {
        let phase = transfer.phase
        let kind: Kind =
            switch phase {
            case .failed: .failed
            case .expired: .expired
            case .canceled: .canceled
            default: .unexpected
            }
        let fallback =
            switch phase {
            case .expired: "The preview was not confirmed in time, so nothing was saved."
            case .canceled: "The transfer was canceled."
            default: "The transfer was in the phase \(phase.rawValue)."
            }
        self.init(
            id: transfer.id, kind: kind, code: transfer.error?.code ?? phase.rawValue,
            message: transfer.error?.message ?? fallback, cause: nil, transfer: transfer)
    }
}

extension TransferFailure {
    init(unreadable transfer: Transfer) {
        self.init(
            id: transfer.id, kind: .unexpected, code: "report_unreadable",
            message: "The transfer ended in the phase \(transfer.phase.rawValue) without the report this call reads.",
            cause: nil, transfer: transfer)
    }

    init(request cause: any Error, id: String) {
        if let cause = cause as? MarfaError {
            self.init(request: cause, id: id)
        } else {
            self.init(
                id: id, kind: .request, code: "request_failed", message: String(describing: cause), cause: nil,
                transfer: nil)
        }
    }
}
