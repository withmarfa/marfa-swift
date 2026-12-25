import Foundation
internal import MarfaTypes
import Synchronization

package final class Connection: Sendable {
    package let session: URLSession

    package init(base: URLSession?, timeout: Duration) {
        let configuration = base?.configuration.copy() as? URLSessionConfiguration ?? .ephemeral
        configuration.timeoutIntervalForRequest =
            Double(timeout.components.seconds)
            + Double(timeout.components.attoseconds) / 1e18
        session = URLSession(configuration: configuration, delegate: RefusesRedirects(), delegateQueue: nil)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }
}

// A followed redirect could carry the credential to another host, so the redirect itself is the answer.
private final class RefusesRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

package func refusal(
    status: UInt16, contract served: String?, declaredCode: String? = nil, location: String?, retryAfter: String?,
    date: String? = nil, challenge: String? = nil, requestId: String?, origin: String, write: Bool,
    body: () async -> String
) async -> MarfaError? {
    if (300..<400).contains(status) {
        return .redirected(
            origin: origin, status: status, location: location,
            message: "\(origin) answered \(status) redirecting the request, which is never followed",
            server: ServerAnswer(status: status, code: nil, details: nil, requestId: requestId))
    }
    let expected = UInt64(marfaContractVersion)
    let success = (200..<300).contains(status)
    switch served {
    case String(expected)?:
        if success { return nil }
    case nil where !success:
        let text = await body()
        return .unnamed(
            status: status,
            message: "\(origin) answered \(status) naming no contract, taken as from something in front of the "
                + "server" + (text.isEmpty ? "" : ": \(text.prefix(200))"),
            server: ServerAnswer(
                status: status, code: nil, details: nil, requestId: requestId,
                retryAfterSeconds: retryAfterSeconds(retryAfter, date: date)))
    default:
        let named = served.map { "contract \($0)" } ?? "no contract"
        let declined = status == 412 && declaredCode == "contract_mismatch"
        return .contractMismatch(
            served: served, expected: expected, status: status, writeSent: write && !declined,
            message: "\(origin) answered \(status) naming \(named), and this build speaks contract \(expected)"
                + (declined ? ". The server refused this request before it acted" : ""),
            server: ServerAnswer(
                status: status, code: declined ? declaredCode : nil, details: nil, requestId: requestId))
    }
    let text = await body()
    let refused = RefusalBody(text)
    let code = refused?.code ?? "unknown"
    let message = refused?.message ?? String(text.prefix(200))
    let shown = message.isEmpty ? "\(origin) answered \(status)" : message
    let answer = ServerAnswer(
        status: status, code: refused?.code, details: refused?.details, requestId: requestId,
        retryAfterSeconds: retryAfterSeconds(retryAfter, date: date))
    switch status {
    case 400 where code == "unknown_type": return .unknownType(message: shown, server: answer)
    case 412 where code == "contract_mismatch":
        return .contractMismatch(
            served: served, expected: expected, status: status, writeSent: false,
            message: "\(origin) refused the request before it acted: \(shown)", server: answer)
    case 400, 422: return .validation(code: code, message: shown, details: nil, server: answer)
    case 401 where code == "insufficient_user_authentication":
        return .confirmationRequired(maxAgeSeconds: maxAge(challenge), message: shown, server: answer)
    case 401: return .unauthorized(code: code, message: shown, server: answer)
    case 403 where code == "app_sign_in_required":
        return .appSignInRequired(
            message: "Do this from an app you signed in to. An API key cannot do it.", server: answer)
    case 403: return .forbidden(code: code, message: shown, server: answer)
    case 404: return .notFound(code: code, message: shown, server: answer)
    case 409 where code == "version_conflict": return .versionConflict(message: shown, server: answer)
    case 409 where code == "state_conflict":
        return .validation(code: code, message: shown, details: answer.details, server: answer)
    case 409 where code == "instance_changed": return .instanceChanged(message: shown, server: answer)
    case 429:
        return .rateLimited(
            code: code, message: shown, retryAfterSeconds: retryAfterSeconds(retryAfter, date: date), server: answer)
    default: return .server(status: status, code: code, message: shown, details: answer.details, server: answer)
    }
}

func maxAge(_ challenge: String?) -> UInt64? {
    guard let challenge, let found = challenge.range(of: "max_age=") else { return nil }
    let digits = challenge[found.upperBound...].drop { $0 == "\"" }.prefix { $0.isASCII && $0.isNumber }
    return UInt64(digits)
}

private struct RefusalBody {
    let code: String
    let message: String
    let details: JSONValue?

    private struct Envelope: Decodable {
        struct Error: Decodable {
            let code: String
            let message: String?
            let details: JSONValue?
        }
        let error: Error
    }

    init?(_ text: String) {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(text.utf8)) else { return nil }
        code = envelope.error.code
        message = envelope.error.message ?? ""
        details = envelope.error.details
    }
}

package func connectionFailure(_ error: any Error, origin: String) -> MarfaError? {
    if let error = error as? MarfaError { return error }
    if error is CancellationError { return .canceled(message: "the request to \(origin) was canceled") }
    guard let error = error as? URLError else { return nil }
    switch error.code {
    case .cancelled: return .canceled(message: "the request to \(origin) was canceled")
    case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
        return .noConnection(message: "the device is offline, so nothing was sent to \(origin)")
    case .timedOut: return .network(message: "\(origin) did not answer in time")
    default: return .network(message: "\(origin) could not be reached: \(error.localizedDescription)")
    }
}

package struct ServerReply: Sendable {
    package let status: UInt16
    package let retryAfterSeconds: UInt64?
    package let data: Data
}

extension Server {
    package static func instanceHeaders(_ instanceID: String?) throws(MarfaError) -> [String: String] {
        guard let instanceID else { return [:] }
        guard ItemID.isValid(instanceID) else {
            throw .invalid(message: "an instance's ID is a lowercase UUIDv7")
        }
        return ["X-Marfa-Instance-Id": instanceID]
    }

    // `timeout` limits each try of the call, renewal and second request included. A renewal already under way
    // finishes on its own, so the token it keeps is never lost.
    package func send(
        _ method: String, _ path: String, query: [URLQueryItem] = [], headers: [String: String] = [:],
        body: Data? = nil, timeout: Duration, openWhenSignedOut: Bool = false, anonymous: Bool = false,
        accepting: (@Sendable (_ status: UInt16, _ body: Data) -> Bool)? = nil
    ) async throws(MarfaError) -> Data {
        try await exchanged(
            method, path, query: query, headers: headers, body: body, timeout: timeout,
            openWhenSignedOut: openWhenSignedOut, anonymous: anonymous, answering: false, accepting: accepting
        ).data
    }

    // A `401` or `403` still throws, so the sign-in is renewed first; every other answer comes back as it is.
    package func answered(
        _ method: String, _ path: String, query: [URLQueryItem] = [], headers: [String: String] = [:],
        body: Data? = nil, timeout: Duration
    ) async throws(MarfaError) -> ServerReply {
        try await exchanged(
            method, path, query: query, headers: headers, body: body, timeout: timeout, openWhenSignedOut: false,
            anonymous: false, answering: true, accepting: nil)
    }

    private func exchanged(
        _ method: String, _ path: String, query: [URLQueryItem], headers: [String: String], body: Data?,
        timeout: Duration, openWhenSignedOut: Bool, anonymous: Bool, answering: Bool,
        accepting: (@Sendable (UInt16, Data) -> Bool)?
    ) async throws(MarfaError) -> ServerReply {
        let mark = confirmationMark()
        let token: String
        if anonymous {
            token = ""
        } else {
            do {
                token = try currentToken()
            } catch .signedOut where openWhenSignedOut {
                token = ""
            }
        }
        do {
            return try await timed(
                method, path, query: query, headers: headers, body: body, timeout: timeout, token: token,
                anonymous: anonymous, answering: answering, accepting: accepting)
        } catch .confirmationRequired(let maxAge, let message, let answer) {
            // The sheet waits for a person, so the call's time limit starts again once it closes.
            let confirmed = try await confirmedToken(
                since: mark,
                challenge: .confirmationRequired(maxAgeSeconds: maxAge, message: message, server: answer))
            return try await timed(
                method, path, query: query, headers: headers, body: body, timeout: timeout, token: confirmed,
                anonymous: anonymous, answering: answering, accepting: accepting)
        }
    }

    private func timed(
        _ method: String, _ path: String, query: [URLQueryItem], headers: [String: String], body: Data?,
        timeout: Duration, token: String, anonymous: Bool, answering: Bool,
        accepting: (@Sendable (UInt16, Data) -> Bool)?
    ) async throws(MarfaError) -> ServerReply {
        let first = FirstAnswer<Result<ServerReply, MarfaError>>()
        let work = Task {
            do throws(MarfaError) {
                let reply = try await unlimited(
                    method, path, query: query, headers: headers, body: body, timeout: timeout, token: token,
                    anonymous: anonymous, answering: answering, accepting: accepting)
                first.answer(.success(reply))
            } catch {
                first.answer(.failure(error))
            }
        }
        let origin = origin
        let timer = Task {
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            first.answer(.failure(.network(message: "\(origin) did not answer within \(timeout)")))
            work.cancel()
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            await first.value
        } onCancel: {
            first.answer(.failure(.canceled(message: "the request to \(origin) was canceled")))
            work.cancel()
        }.get()
    }

    private func unlimited(
        _ method: String, _ path: String, query: [URLQueryItem], headers: [String: String], body: Data?,
        timeout: Duration, token: String, anonymous: Bool, answering: Bool,
        accepting: (@Sendable (UInt16, Data) -> Bool)?
    ) async throws(MarfaError) -> ServerReply {
        let request = try makeRequest(method, path, query: query, headers: headers, body: body)
        let connection = Connection(base: signInSession, timeout: timeout)
        let write = method != "GET" && method != "HEAD"
        let first = try await exchange(request, token, connection)
        if let taken = Self.taken(first, answering: answering, accepting: accepting) { return taken }
        guard let refused = await refusal(first, write: write) else { return Self.reply(first) }
        guard case .unauthorized = refused, !anonymous, let renewed = try await renewedToken(refused: token) else {
            throw refused
        }
        let again = try await exchange(request, renewed, connection)
        if let taken = Self.taken(again, answering: answering, accepting: accepting) { return taken }
        if let refusedAgain = await refusal(again, write: write) { throw refusedAgain }
        return Self.reply(again)
    }

    package func makeRequest(
        _ method: String, _ path: String, query: [URLQueryItem], headers: [String: String], body: Data?
    ) throws(MarfaError) -> URLRequest {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw .invalid(message: "the address of \(origin) is not one a request can be made to")
        }
        var base = components.percentEncodedPath
        while base.hasSuffix("/") { base.removeLast() }
        components.percentEncodedPath = base + path
        components.percentEncodedQuery =
            query.isEmpty
            ? nil
            : query.map { "\(Server.queryPart($0.name))=\(Server.queryPart($0.value ?? ""))" }.joined(separator: "&")
        guard let target = components.url else {
            throw .invalid(message: "the request to \(origin) could not be made")
        }
        var request = URLRequest(url: target)
        request.httpMethod = method
        request.httpBody = body
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if body != nil, request.value(forHTTPHeaderField: "Content-Type") == nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        ContractHeader.apply(to: &request, path: path)
        return request
    }

    private static func reply(_ answer: (HTTPURLResponse, Data)) -> ServerReply {
        ServerReply(
            status: UInt16(clamping: answer.0.statusCode),
            retryAfterSeconds: retryAfterSeconds(
                answer.0.value(forHTTPHeaderField: "Retry-After"), date: answer.0.value(forHTTPHeaderField: "Date")),
            data: answer.1)
    }

    private static func taken(
        _ answer: (HTTPURLResponse, Data), answering: Bool, accepting: (@Sendable (UInt16, Data) -> Bool)?
    ) -> ServerReply? {
        let status = UInt16(clamping: answer.0.statusCode)
        let named = answer.0.value(forHTTPHeaderField: ContractHeader.name) == String(marfaContractVersion)
        let accepted =
            answering
            ? !(300..<400).contains(status) && (named ? status != 401 && status != 403 : !(200..<300).contains(status))
            : named && accepting?(status, answer.1) == true
        return accepted ? reply(answer) : nil
    }

    private func exchange(
        _ request: URLRequest, _ token: String, _ connection: Connection
    ) async throws(MarfaError) -> (HTTPURLResponse, Data) {
        var request = request
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        do {
            let (data, response) = try await connection.session.data(for: request)
            guard let response = response as? HTTPURLResponse else {
                throw MarfaError.network(message: "\(origin) did not answer with http")
            }
            return (response, data)
        } catch {
            throw connectionFailure(error, origin: origin)
                ?? .network(message: "\(origin) could not be reached: \(error.localizedDescription)")
        }
    }

    private func refusal(_ answer: (HTTPURLResponse, Data), write: Bool) async -> MarfaError? {
        let (response, data) = answer
        return await Marfa.refusal(
            status: UInt16(clamping: response.statusCode),
            contract: response.value(forHTTPHeaderField: ContractHeader.name),
            declaredCode: response.value(forHTTPHeaderField: "X-Error-Code"),
            location: response.value(forHTTPHeaderField: "Location"),
            retryAfter: response.value(forHTTPHeaderField: "Retry-After"),
            date: response.value(forHTTPHeaderField: "Date"),
            challenge: response.value(forHTTPHeaderField: "WWW-Authenticate"),
            requestId: response.value(forHTTPHeaderField: "X-Request-ID"), origin: origin, write: write
        ) { String(decoding: data.prefix(64 * 1024), as: UTF8.self) }
    }

    package static func segment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: segmentCharacters) ?? value
    }

    // `URLQueryItem` leaves `+` as it is, which a server reads as a space, so this escapes it with the separators.
    static func queryPart(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: queryCharacters) ?? value
    }

    private static let queryCharacters: CharacterSet = {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+")
        return allowed
    }()

    private static let segmentCharacters: CharacterSet = {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove("/")
        return allowed
    }()
}

package final class FirstAnswer<Value: Sendable>: Sendable {
    private enum State {
        case waiting
        case listening(CheckedContinuation<Value, Never>)
        case answered(Value)
        case taken
    }

    private let state = Mutex(State.waiting)

    package init() {}

    package func answer(_ value: Value) {
        let listener = state.withLock { state -> CheckedContinuation<Value, Never>? in
            switch state {
            case .waiting:
                state = .answered(value)
                return nil
            case .listening(let continuation):
                state = .taken
                return continuation
            case .answered, .taken: return nil
            }
        }
        listener?.resume(returning: value)
    }

    package var value: Value {
        get async {
            await withCheckedContinuation { continuation in
                let ready = state.withLock { state -> Value? in
                    guard case .answered(let value) = state else {
                        state = .listening(continuation)
                        return nil
                    }
                    state = .taken
                    return value
                }
                if let ready { continuation.resume(returning: ready) }
            }
        }
    }
}

// Every request carries it but a read of the server's root or of `/health`, so a build made for another contract can
// still learn which one a server speaks.
package enum ContractHeader {
    package static let name = "X-Marfa-Contract"

    package static func value(method: String, path: String) -> String? {
        let path = path.prefix { $0 != "?" }
        if method == "GET", path.isEmpty || path == "/" || path == "/health" { return nil }
        return String(marfaContractVersion)
    }

    static func apply(to request: inout URLRequest, path: String) {
        request.setValue(nil, forHTTPHeaderField: name)
        if let value = value(method: request.httpMethod ?? "GET", path: path) {
            request.setValue(value, forHTTPHeaderField: name)
        }
    }
}
