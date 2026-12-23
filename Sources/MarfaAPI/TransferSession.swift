import Foundation
import Marfa
import MarfaTypes
import Synchronization

typealias Transfer = Components.Schemas.Transfer

protocol TransferClock: Sendable {
    var now: Duration { get }
    func sleep(for pause: Duration) async throws
}

struct ContinuousTransferClock: TransferClock {
    private static let origin = ContinuousClock.now

    var now: Duration { Self.origin.duration(to: .now) }

    func sleep(for pause: Duration) async throws { try await Task.sleep(for: pause) }
}

extension TransferClock where Self == ContinuousTransferClock {
    static var continuous: Self { .init() }
}

// What a transfer operation has done so far, so that a cancel can finish what it began.
final class TransferProgress: Sendable {
    struct Start: Sendable {
        let key: String
        let body: Components.Schemas.TransferRequest
    }

    private struct State {
        var start: Start?
        var id: String?
        var last: Transfer?
        var confirmSent = false
    }

    private let state: Mutex<State>

    init(id: String? = nil) { state = Mutex(State(id: id)) }

    var start: Start? { state.withLock { $0.start } }
    var id: String? { state.withLock { $0.id } }
    var last: Transfer? { state.withLock { $0.last } }
    var confirmSent: Bool { state.withLock { $0.confirmSent } }

    func starting(_ start: Start) { state.withLock { $0.start = start } }
    func confirming() { state.withLock { $0.confirmSent = true } }

    func saw(_ transfer: Transfer) {
        state.withLock {
            $0.id = transfer.id
            $0.last = transfer
        }
    }
}

// Sends the requests of one transfer operation. Each request is sent again within a budget of its own while a send
// would fare better, and throws `MarfaError` or, in a canceled task, `CancellationError`.
struct TransferSession: Sendable {
    static let firstWait = Duration.milliseconds(100)
    static let longestWait = Duration.milliseconds(1500)
    static let retryFor = Duration.seconds(120)
    // The server holds a cancel's answer for up to 15 seconds while the transfer stops.
    static let cancelTimeout = Duration.seconds(20)

    let client: Client
    let cancelClient: Client
    let clock: any TransferClock
    let onUpdate: TransferUpdate?

    init(client: Client, cancelClient: Client, clock: any TransferClock, onUpdate: TransferUpdate?) {
        self.client = client
        self.cancelClient = cancelClient
        self.clock = clock
        self.onUpdate = onUpdate
    }

    init(_ server: Server, timeout: Duration, clock: any TransferClock, onUpdate: TransferUpdate? = nil) {
        self.init(
            client: Client(server, timeout: timeout),
            cancelClient: Client(server, timeout: max(timeout, Self.cancelTimeout)),
            clock: clock, onUpdate: onUpdate)
    }

    func with(onUpdate: TransferUpdate?) -> TransferSession {
        TransferSession(client: client, cancelClient: cancelClient, clock: clock, onUpdate: onUpdate)
    }

    static func hasEnded(_ transfer: Transfer) -> Bool {
        switch transfer.phase {
        case .completed, .failed, .canceled, .expired: true
        case .queued, .reading, .previewed, .writing: false
        case .other: transfer.finishedAt != nil
        }
    }

    // MARK: Requests

    func start(_ request: Components.Schemas.TransferRequest, key: String) async throws -> Transfer {
        let transfer = try await patiently(retryingInFlight: true) { () async throws(MarfaError) -> Transfer in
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
        try await patiently { () async throws(MarfaError) -> Transfer in
            try await answer("getTransfer") {
                try await client.getTransfer(.init(path: .init(id: id))).ok.body.json
            }
        }
    }

    func cancel(_ id: String) async throws -> TransferCancellation {
        try await patiently { () async throws(MarfaError) -> TransferCancellation in
            try await answer("cancelTransfer") {
                let answer = try await cancelClient.cancelTransfer(.init(path: .init(id: id))).ok.body.json
                if let transfer = answer.value1 { return .transfer(transfer) }
                if let status = answer.value2 { return .status(status) }
                throw MarfaError.decoding(
                    message: "the server answered cancelTransfer with neither a transfer nor a status")
            }
        }
    }

    enum Confirmation {
        case sent(Transfer)
        case refused(MarfaError)
    }

    // A confirm whose answer was lost is sent again only while the transfer still reads as previewed, so the write is
    // never asked for twice.
    func confirm(_ id: String) async throws -> Confirmation {
        var patience = Patience(clock: clock)
        while true {
            do throws(MarfaError) {
                let confirmed = try await answer("confirmTransfer") {
                    try await client.confirmTransfer(.init(path: .init(id: id))).accepted.body.json
                }
                onUpdate?(confirmed)
                return .sent(confirmed)
            } catch {
                guard !Task.isCancelled, let wait = patience.wait(after: error) else { return .refused(error) }
                try await clock.sleep(for: wait)
            }
            let reading = try await read(id)
            if reading.phase != .previewed { return .sent(reading) }
        }
    }

    private func patiently<T>(
        retryingInFlight: Bool = false, _ send: () async throws(MarfaError) -> T
    ) async throws -> T {
        var patience = Patience(clock: clock, retryingInFlight: retryingInFlight)
        while true {
            do throws(MarfaError) {
                return try await send()
            } catch {
                guard !Task.isCancelled, let wait = patience.wait(after: error) else { throw error }
                try await clock.sleep(for: wait)
            }
        }
    }

    // MARK: Following

    func startNew(_ request: Components.Schemas.TransferRequest, _ progress: TransferProgress) async throws -> Transfer
    {
        let key = "marfa-swift-transfer-\(UUID().uuidString.lowercased())"
        try Task.checkCancellation()
        progress.starting(.init(key: key, body: request))
        let started = try await start(request, key: key)
        progress.saw(started)
        return started
    }

    func look(_ id: String, _ progress: TransferProgress) async throws -> Transfer {
        let transfer = try await read(id)
        progress.saw(transfer)
        onUpdate?(transfer)
        return transfer
    }

    // Reads the transfer until `reached` holds or it ends.
    func follow(
        _ id: String, _ progress: TransferProgress, until reached: (Transfer) -> Bool = { _ in false }
    ) async throws -> Transfer {
        var wait = Self.firstWait
        while true {
            let transfer = try await look(id, progress)
            if Self.hasEnded(transfer) || reached(transfer) { return transfer }
            try await clock.sleep(for: wait)
            wait = min(wait * 2, Self.longestWait)
        }
    }

    func finish(_ id: String, _ progress: TransferProgress) async throws -> Transfer {
        let ended = try await follow(id, progress)
        guard ended.phase == .completed else { throw TransferFailure(ending: ended) }
        return ended
    }

    // Reads the transfer until it ends, with a budget of its own, and returns the last reading, which is open when the
    // budget ran out.
    func untilEnded(_ id: String, _ progress: TransferProgress) async throws -> Transfer {
        let since = clock.now
        var wait = Self.firstWait
        while true {
            let transfer = try await look(id, progress)
            if Self.hasEnded(transfer) || clock.now - since > Self.retryFor { return transfer }
            try await clock.sleep(for: wait)
            wait = min(wait * 2, Self.longestWait)
        }
    }

    func confirmed(_ id: String, _ progress: TransferProgress) async throws -> Transfer {
        try Task.checkCancellation()
        progress.confirming()
        if case .refused(let cause) = try await confirm(id) {
            let reading: Transfer
            do {
                reading = try await look(id, progress)
            } catch let error as MarfaError {
                throw TransferFailure(request: error, id: id, transfer: progress.last)
            }
            switch reading.phase {
            case .completed: return reading
            case .failed, .expired, .canceled: throw TransferFailure(ending: reading)
            case .queued, .reading, .writing: break
            case .previewed, .other: throw TransferFailure(request: cause, id: id, transfer: reading)
            }
        }
        return try await finish(id, progress)
    }

    // MARK: Cancellation

    // Deals with a canceled task once its transfer may exist. A canceled task fails every request it sends at once,
    // so the cancel and the wait for the end run in a task of their own.
    func guarded<T>(
        _ progress: TransferProgress, completed: (Transfer) throws -> T, body: () async throws -> T
    ) async throws -> T {
        do {
            let result = try await body()
            guard Task.isCancelled, !(progress.last.map(Self.hasEnded) ?? false) else {
                return result
            }
        } catch {
            guard Task.isCancelled || error is CancellationError else {
                if let cause = error as? MarfaError, let id = progress.id {
                    throw TransferFailure(request: cause, id: id, transfer: progress.last)
                }
                throw error
            }
        }
        let quiet = with(onUpdate: nil)
        let wound = await Task.detached { await quiet.windDown(progress) }.value
        switch wound {
        case .nothing: throw CancellationError()
        case .failed(let failure): throw failure
        case .elsewhere(let status): throw TransferFailure(startedElsewhere: status)
        case .ended(let transfer):
            switch transfer.phase {
            case .completed: return try completed(transfer)
            case .canceled where !progress.confirmSent: throw CancellationError()
            default: throw TransferFailure(ending: transfer)
            }
        }
    }

    enum Wound: Sendable {
        case nothing
        case ended(Transfer)
        case elsewhere(Components.Schemas.TransferStatus)
        case failed(TransferFailure)
    }

    // Names the transfer a canceled start made, cancels it and reads until it ends.
    func windDown(_ progress: TransferProgress) async -> Wound {
        if progress.id == nil {
            guard let sent = progress.start else { return .nothing }
            guard let replayed = try? await start(sent.body, key: sent.key) else { return .nothing }
            progress.saw(replayed)
        }
        guard let id = progress.id else { return .nothing }
        if let last = progress.last, Self.hasEnded(last) { return .ended(last) }
        let answered: Transfer
        do {
            switch try await cancel(id) {
            case .transfer(let transfer): answered = transfer
            case .status(let status): return .elsewhere(status)
            }
        } catch let cause as MarfaError {
            if Patience.refuses(cause), let reading = try? await read(id), Self.hasEnded(reading) {
                progress.saw(reading)
                return .ended(reading)
            }
            return .failed(TransferFailure(cancelFailed: cause, id: id, transfer: progress.last))
        } catch {
            return .failed(TransferFailure(request: error, id: id, transfer: progress.last))
        }
        progress.saw(answered)
        do {
            let settled = Self.hasEnded(answered) ? answered : try await untilEnded(id, progress)
            return Self.hasEnded(settled)
                ? .ended(settled) : .failed(TransferFailure(unfinished: settled, cause: nil))
        } catch let cause as MarfaError {
            return .failed(TransferFailure(unfinished: progress.last ?? answered, cause: cause))
        } catch {
            return .failed(TransferFailure(request: error, id: id, transfer: progress.last))
        }
    }

    // Cancels a transfer that has not ended and returns the reading that shows it ended, or the status of one another
    // credential started.
    func cancelAnyTransfer(_ id: String) async throws -> TransferCancellation {
        let quiet = with(onUpdate: nil)
        switch await Task.detached(operation: { await quiet.windDown(TransferProgress(id: id)) }).value {
        case .ended(let transfer): return .transfer(transfer)
        case .elsewhere(let status): return .status(status)
        case .failed(let failure): throw failure
        case .nothing: throw CancellationError()
        }
    }

    // Cancels a transfer this session started and returns the reading that shows it ended.
    func cancelAndEnd(_ id: String) async throws -> Transfer {
        switch try await cancelAnyTransfer(id) {
        case .transfer(let transfer): return transfer
        case .status(let status): throw TransferFailure(startedElsewhere: status)
        }
    }
}

struct Patience {
    private let clock: any TransferClock
    private let retryingInFlight: Bool
    private var firstFailure: Duration?
    private var backoff = TransferSession.firstWait

    init(clock: any TransferClock, retryingInFlight: Bool = false) {
        self.clock = clock
        self.retryingInFlight = retryingInFlight
    }

    // How long to wait before sending the request again, or `nil` when another send would fare no better: a refusal,
    // a wait the server asked for that is longer than what is left of the budget, or a budget that has run out.
    mutating func wait(after error: MarfaError) -> Duration? {
        guard let asked = Self.retry(error, inFlight: retryingInFlight) else { return nil }
        let since = firstFailure ?? clock.now
        firstFailure = since
        let left = TransferSession.retryFor - (clock.now - since)
        guard left > .zero else { return nil }
        let wait: Duration
        if let asked, asked > 0 {
            let requested = Duration.seconds(Int64(clamping: asked))
            guard requested <= left else { return nil }
            wait = requested
        } else {
            wait = min(backoff, left)
        }
        backoff = min(backoff * 2, TransferSession.longestWait)
        return wait
    }

    static func refuses(_ error: MarfaError) -> Bool { retry(error, inFlight: false) == nil }

    // `nil` is a failure that is never sent again; a value is how many seconds the server asked for, `nil` for none.
    private static func retry(_ error: MarfaError, inFlight: Bool) -> UInt64?? {
        switch error {
        case .network, .noConnection, .decoding: .some(nil)
        case .rateLimited(_, _, let seconds, let server): .some(seconds ?? server?.retryAfterSeconds)
        case .server(409, "idempotency_key_in_flight", _, _, let server) where inFlight:
            .some(server?.retryAfterSeconds)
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

    init(cancelFailed cause: MarfaError, id: String, transfer: Transfer?) {
        self.init(
            id: id, kind: .request, code: "cancel_failed",
            message: "The transfer could not be canceled: \(cause.message)", cause: cause, transfer: transfer)
    }

    init(startedElsewhere status: Components.Schemas.TransferStatus) {
        self.init(
            id: status.id, kind: .request, code: "cancel_failed",
            message: "The transfer was started by another credential, so this call cannot follow it to its end.",
            cause: nil, transfer: nil)
    }

    init(unfinished transfer: Transfer, cause: MarfaError?) {
        self.init(
            id: transfer.id, kind: .request, code: "cancel_unfinished",
            message:
                "The transfer was canceled but was still in the phase \(transfer.phase.rawValue) when this stopped "
                + "waiting for it to end.",
            cause: cause, transfer: transfer)
    }

    init(downloadCanceled transfer: Transfer) {
        self.init(
            id: transfer.id, kind: .request, code: "download_canceled",
            message: "The export completed but the task was canceled before its file arrived.", cause: nil,
            transfer: transfer)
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
