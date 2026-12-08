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
    // never asked for twice. A canceled task cancels the transfer, whether the confirm was in flight, waiting to be
    // sent again or waiting on a reading.
    func confirm(_ id: String) async throws {
        do {
            try await confirmOnce(id)
        } catch {
            guard Task.isCancelled || error is CancellationError else { throw TransferFailure(request: error, id: id) }
            _ = try await cancelForCanceledTask(id)
            return
        }
        if Task.isCancelled { _ = try await cancelForCanceledTask(id) }
    }

    private func confirmOnce(_ id: String) async throws {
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
            let reading = try await read(id)
            if Task.isCancelled { throw CancellationError() }
            if reading.phase != .previewed { return }
        }
    }

    // MARK: Following

    // Follows the transfer to its end and returns it only when it ended `completed`.
    func finish(_ id: String) async throws -> Transfer {
        let ended = try await follow(id)
        guard ended.phase == .completed else { throw TransferFailure(ending: ended) }
        return ended
    }

    // Reads the transfer until `reached` holds or it ends. A canceled task cancels the transfer, whether it was
    // waiting, had a reading in flight or had just read one that `reached` accepts.
    func follow(
        _ id: String, until reached: @Sendable (Transfer) -> Bool = { _ in false }
    ) async throws -> Transfer {
        var wait = Self.firstWait
        while true {
            let transfer: Transfer
            do {
                transfer = try await read(id)
            } catch {
                if Task.isCancelled || error is CancellationError { return try await cancelForCanceledTask(id) }
                throw TransferFailure(request: error, id: id)
            }
            onUpdate?(transfer)
            if Self.ended.contains(transfer.phase) { return transfer }
            if Task.isCancelled { return try await cancelForCanceledTask(id) }
            if reached(transfer) { return transfer }
            do {
                try await sleep(wait)
            } catch {
                if Task.isCancelled || error is CancellationError { return try await cancelForCanceledTask(id) }
                throw error
            }
            wait = min(wait * 2, Self.longestWait)
        }
    }

    // One try, in a task of its own so the caller's cancellation does not stop it. A transfer that completed before
    // the cancel reached it is returned, so its report is not lost. Otherwise this throws the caller's cancellation,
    // or a failure that keeps the id when the cancel got no answer.
    func cancelForCanceledTask(_ id: String) async throws -> Transfer {
        let run = self
        let answered = await Task.detached { () -> Result<Transfer, MarfaError> in
            do throws(MarfaError) {
                return .success(
                    try await answer("cancelTransfer") {
                        try await run.client.cancelTransfer(.init(path: .init(id: id))).ok.body.json
                    })
            } catch {
                return .failure(error)
            }
        }.value
        switch answered {
        case .success(let transfer):
            onUpdate?(transfer)
            guard transfer.phase == .completed else { throw CancellationError() }
            return transfer
        case .failure(let error): throw TransferFailure(cancelFailed: error, id: id)
        }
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

    func waitOut(_ patience: inout Patience, after error: MarfaError) async throws {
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
    init(cancelFailed cause: MarfaError, id: String) {
        self.init(
            id: id, kind: .request, code: "cancel_failed",
            message: "The task was canceled, but the transfer could not be canceled: \(cause.message)", cause: cause,
            transfer: nil)
    }

    init(unreadable transfer: Transfer) {
        self.init(
            id: transfer.id, kind: .unexpected, code: "report_unreadable",
            message: "The transfer ended in the phase \(transfer.phase.rawValue) without the report this call reads.",
            cause: nil, transfer: transfer)
    }

    init(request cause: any Error, id: String, transfer: Transfer? = nil) {
        if let failure = cause as? TransferFailure {
            self = failure
        } else if let cause = cause as? MarfaError {
            self.init(
                id: id, kind: .request, code: "request_failed", message: cause.message, cause: cause,
                transfer: transfer)
        } else {
            self.init(
                id: id, kind: .request, code: "request_failed", message: String(describing: cause), cause: nil,
                transfer: transfer)
        }
    }
}
