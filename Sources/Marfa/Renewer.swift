import Foundation
package import MarfaCore
import Synchronization

final class TokenRenewer: CredentialRenewer {
    private let credential: Credential

    init(_ credential: Credential) {
        self.credential = credential
    }

    func renew(refused: String) throws -> String {
        // The core asks from its own threads; this blocks on the lease and a request.
        if Thread.isMainThread { throw RenewalError.Failed(message: "a renewal never runs on the main thread") }
        let place = credential.place
        let transport = credential.transport
        let origin = place.account
        let lease: RenewalLease
        do {
            lease = try RenewalLease.take(place, transport)
        } catch is RenewalLease.Held {
            throw RenewalError.Unavailable(message: "another process is renewing the sign-in to \(origin)")
        } catch {
            throw RenewalError.Unavailable(message: "the keychain could not be read: \(error)")
        }
        let kept: KeptSignIn
        let sent: String
        let request: URLRequest
        do {
            guard let read = try read(place) else {
                throw RenewalError.Ended(message: "the app is not signed in to \(origin)")
            }
            if read.accessToken != refused {
                lease.release()
                return read.accessToken
            }
            guard let refreshToken = read.refreshToken else {
                try? place.drop()
                throw RenewalError.Ended(message: "the sign-in to \(origin) holds no refresh token")
            }
            request = try Self.refresh(at: read.tokenEndpoint, kept: read, sent: refreshToken)
            kept = read
            sent = refreshToken
        } catch {
            lease.release()
            throw error
        }
        return try ask(request, sent: sent, kept: kept, lease: lease, transport: transport)
    }

    private func ask(
        _ request: URLRequest, sent: String, kept: KeptSignIn, lease: RenewalLease, transport: SignInTransport
    ) throws(RenewalError) -> String {
        let place = credential.place
        let origin = place.account
        let settled = Settled()
        let pending = Pending()
        let deadline = DispatchTime.now() + transport.requestLimit.seconds
        guard
            let activity = BackgroundActivity.begin(
                "Renewing the sign-in", onExpiry: { pending.expire() })
        else {
            lease.release()
            throw .Unavailable(message: "the app is being suspended, so the sign-in was not renewed")
        }
        // Marked before the request goes, so a process that ends before the answer is recorded leaves the mark.
        let marked = Self.mark(renewing: true, sent: sent, place: place, lease: lease)
        let finish: @Sendable (Result<String, RenewalError>) -> Void = { result in
            if marked { Self.mark(renewing: false, sent: sent, place: place, lease: lease) }
            lease.release()
            settled.set(result)
            activity.end()
        }
        // A request that ended with no answer may have spent the refresh token, so record it before the lease goes.
        let fail: @Sendable (Cut) -> Void = { cut in
            if cut.mayHaveReachedServer { Self.markUncertain(sent: sent, place: place, lease: lease) }
            finish(.failure(cut.error))
        }
        let step: @Sendable (URLRequest, @escaping @Sendable (Result<Answer, Cut>) -> Void) -> Void = {
            request, then in
            Self.send(request, transport: transport, pending: pending, deadline: deadline) {
                then(Self.received($0, origin: origin))
            }
        }
        // The token `settle` names from a 200 answer the sign-in cannot take is revoked before the lease goes.
        let conclude: @Sendable (Answer, Discovery?) -> Void = { answer, advertised in
            let settlement = Self.settle(
                answer, sent: sent, kept: kept, place: place, lease: lease, advertised: advertised)
            guard let orphan = settlement.orphan, let request = orphan.request else {
                finish(settlement.result)
                return
            }
            step(request) { _ in finish(settlement.result) }
        }
        step(request) { first in
            let answer: Answer
            do throws(Cut) { answer = try first.get() } catch {
                fail(error)
                return
            }
            guard Self.tokenEndpointIsGone(answer) else {
                conclude(answer, nil)
                return
            }
            guard let discoveryRequest = URL(string: "\(origin)/.well-known/oauth-authorization-server")
            else {
                finish(.failure(.Failed(message: "\(origin) is not an address a sign-in can use")))
                return
            }
            step(URLRequest(url: discoveryRequest)) { read in
                let advertised: Discovery
                let retry: URLRequest
                do throws(RenewalError) {
                    advertised = try Self.advertised(try read.mapError(\.error).get(), origin: origin)
                    retry = try Self.refresh(at: advertised.tokenEndpoint, kept: kept, sent: sent)
                } catch {
                    finish(.failure(error))
                    return
                }
                // Reading the metadata took time, in which the lease may have lapsed: admit the retry only while this
                // renewal holds it and the kept refresh token is still the one it sent.
                let admitted: Bool
                do {
                    admitted = try lease.whileHeld { try place.read()?.refreshToken == sent } ?? false
                } catch {
                    finish(.failure(.Unavailable(message: "the keychain could not be read: \(error)")))
                    return
                }
                guard admitted else {
                    finish(Self.settledElsewhere(sent: sent, place: place))
                    return
                }
                // A request sent with too little time left could be cut off after the server answered it, losing
                // the new refresh token.
                guard Self.secondsLeft(until: deadline) >= transport.timeLimit.seconds else {
                    finish(.failure(.Unavailable(message: "the renewal ran out of time before it could ask again")))
                    return
                }
                step(retry) { second in
                    do throws(Cut) {
                        let answer = try second.get()
                        conclude(answer, advertised)
                    } catch { fail(error) }
                }
            }
        }
        // The requests run on after this gives up, holding the lease, so a late answer is still kept and no other
        // renewal sends the same refresh token meanwhile. The transport's request limit bounds that, so the lease is
        // let go well within what a waiter for it gives up after.
        guard let result = settled.wait(transport.timeLimit) else {
            throw .Unavailable(message: "the server did not answer the renewal in time")
        }
        return try result.get()
    }

    private static func secondsLeft(until deadline: DispatchTime) -> TimeInterval {
        let now = DispatchTime.now().uptimeNanoseconds
        return deadline.uptimeNanoseconds > now ? Double(deadline.uptimeNanoseconds - now) / 1e9 : 0
    }

    @discardableResult
    private static func mark(renewing: Bool, sent: String, place: SignInPlace, lease: RenewalLease) -> Bool {
        let changed = try? lease.whileHeld {
            guard var current = try place.read(), current.refreshToken == sent, current.renewing != renewing else {
                return false
            }
            current.renewing = renewing
            try place.keep(current)
            return true
        }
        return changed == true
    }

    private static func markUncertain(sent: String, place: SignInPlace, lease: RenewalLease) {
        _ = try? lease.whileHeld {
            guard var current = try place.read(), current.refreshToken == sent, !current.uncertain else { return }
            current.uncertain = true
            try place.keep(current)
        }
    }

    private struct Cut: Error {
        let error: RenewalError
        let mayHaveReachedServer: Bool
    }

    private struct NotSent: Error {}

    private static func send(
        _ request: URLRequest, transport: SignInTransport, pending: Pending, deadline: DispatchTime,
        done: @escaping @Sendable (Result<Answer, any Error>) -> Void
    ) {
        let task = transport.dataTask(for: request) { body, response, error in
            if let error {
                done(.failure(error))
            } else if let http = response as? HTTPURLResponse {
                done(.success(Answer(status: http.statusCode, body: body ?? Data(), headers: http.allHeaderFields)))
            } else {
                done(.failure(URLError(.badServerResponse)))
            }
        }
        guard pending.start(task) else {
            task.cancel()
            done(.failure(NotSent()))
            return
        }
        DispatchQueue.global().asyncAfter(deadline: deadline) { task.cancel() }
    }

    private static func refresh(at endpoint: String, kept: KeptSignIn, sent: String) throws(RenewalError)
        -> URLRequest
    {
        do {
            return try formRequest(
                endpoint, [("grant_type", "refresh_token"), ("refresh_token", sent), ("client_id", kept.clientId)])
        } catch {
            throw .Failed(message: error.description)
        }
    }

    private static func received(_ answered: Result<Answer, any Error>, origin: String) -> Result<Answer, Cut> {
        switch answered {
        case .success(let answer): return .success(answer)
        case .failure(let error) where error is NotSent:
            return .failure(
                Cut(
                    error: .Unavailable(message: "the app is being suspended, so the sign-in was not renewed"),
                    mayHaveReachedServer: false))
        case .failure(let error as URLError) where error.code == .cancelled:
            return .failure(
                Cut(
                    error: .Unavailable(message: "the server did not answer the renewal in time"),
                    mayHaveReachedServer: true))
        case .failure(let error as URLError):
            return .failure(
                Cut(
                    error: .Unavailable(message: "the server could not be reached: \(error.localizedDescription)"),
                    mayHaveReachedServer: !neverConnected.contains(error.code)))
        case .failure(let error):
            return .failure(
                Cut(
                    error: .Failed(message: "the renewal failed: \(error.localizedDescription)"),
                    mayHaveReachedServer: true))
        }
    }

    // Failures that prove the server never saw the request, which goes out only once the connection and its TLS
    // session are up.
    private static let neverConnected: Set<URLError.Code> = [
        .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet,
        .appTransportSecurityRequiresSecureConnection, .secureConnectionFailed, .serverCertificateUntrusted,
        .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot,
        .clientCertificateRejected, .clientCertificateRequired, .internationalRoamingOff, .dataNotAllowed,
        .unsupportedURL, .badURL,
    ]

    private static func tokenEndpointIsGone(_ answer: Answer) -> Bool {
        (answer.status == 404 || answer.status == 410) && answer.oauthError == nil
    }

    // A client error on the metadata read itself, such as a proxy's 403, does not prove the grant ended.
    private static func advertised(_ answer: Answer, origin: String) throws(RenewalError) -> Discovery {
        let gave = "\(origin) gave no sign-in metadata to renew with"
        switch answer.status {
        case 408, 429, 500...:
            throw .Unavailable(message: "\(origin) could not give its sign-in metadata now (\(answer.status))")
        case 300..<400:
            throw .Refused(reason: .redirected, message: "\(gave): the server answered \(answer.status)")
        case 400..<500:
            throw .Refused(reason: .refused, message: "\(gave): the server answered \(answer.status)")
        default:
            break
        }
        do {
            return try Discovery.parse(answer, from: origin)
        } catch {
            throw .Refused(reason: .unreadable, message: "\(gave): \(error)")
        }
    }

    private static func settle(
        _ answer: Answer, sent: String, kept: KeptSignIn, place: SignInPlace, lease: RenewalLease,
        advertised: Discovery?
    ) -> Settlement {
        guard answer.status == 200 else {
            return Settlement(
                result: settleRefused(answer, sent: sent, place: place, lease: lease, advertised: advertised))
        }
        let origin = place.account
        guard let token = try? TokenAnswer.read(answer) else {
            // A 200 may have rotated the refresh token in a body nothing could read.
            markUncertain(sent: sent, place: place, lease: lease)
            return Settlement(
                result: .failure(
                    .Refused(reason: .unreadable, message: "\(origin) answered a renewal this package cannot read")))
        }
        var unkept = false
        let result = written(sent: sent, place: place, lease: lease) { current in
            var renewed = current
            renewed.accessToken = token.accessToken
            renewed.refreshToken = token.refreshToken ?? current.refreshToken
            renewed.scope = token.scope ?? current.scope
            renewed.uncertain = false
            renewed.renewing = false
            if let advertised {
                renewed.tokenEndpoint = advertised.tokenEndpoint
                renewed.revocationEndpoint = advertised.revocationEndpoint
            }
            do {
                try place.keep(renewed)
            } catch {
                // With no new refresh token the server spent none, so the kept entry still renews.
                guard token.refreshToken != nil else {
                    return .failure(
                        .Unavailable(message: "the renewed sign-in to \(origin) could not be kept: \(error)"))
                }
                // The server has spent the old refresh token, so the kept one cannot renew again.
                unkept = true
                try? place.drop()
                return .failure(.Ended(message: "the renewed sign-in to \(origin) could not be kept: \(error)"))
            }
            return .success(renewed.accessToken)
        }
        guard case .failure = result, let endpoint = advertised?.revocationEndpoint ?? kept.revocationEndpoint
        else { return Settlement(result: result) }
        // Revoking the new refresh token would end the grant, which another sign-in on the client may share.
        if unkept {
            return Settlement(
                result: result,
                orphan: Orphan(
                    endpoint: endpoint, token: token.accessToken, hint: "access_token", clientId: kept.clientId))
        }
        // Where the sign-in is gone, nothing holds the grant this answer gave, so end it. Where another holder wrote
        // a sign-in, it may share the grant, and nothing is revoked.
        guard signInIsGone(place) else { return Settlement(result: result) }
        return Settlement(
            result: result,
            orphan: Orphan(
                endpoint: endpoint, token: token.refreshToken ?? sent, hint: "refresh_token", clientId: kept.clientId))
    }

    private static func signInIsGone(_ place: SignInPlace) -> Bool {
        do { return try place.read() == nil } catch { return false }
    }

    private static func settleRefused(
        _ answer: Answer, sent: String, place: SignInPlace, lease: RenewalLease, advertised: Discovery?
    ) -> Result<String, RenewalError> {
        let origin = place.account
        switch (answer.status, answer.oauthError) {
        case (408, _):
            return .failure(.Unavailable(message: "\(origin) timed out renewing the sign-in (408)"))
        case (_, "invalid_grant"), (_, "invalid_client"):
            return written(sent: sent, place: place, lease: lease) { _ in
                try? place.drop()
                return .failure(.Ended(message: "\(origin) ended the sign-in: \(answer.message)"))
            }
        case (429, _), (500..., _):
            return .failure(.Unavailable(message: "\(origin) could not renew the sign-in now (\(answer.status))"))
        case (404, _), (410, _):
            guard advertised != nil, answer.oauthError == nil else { return refused(answer, origin: origin) }
            return written(sent: sent, place: place, lease: lease) { _ in
                try? place.drop()
                return .failure(
                    .Ended(message: "\(origin) has no token endpoint to renew the sign-in at: \(answer.message)"))
            }
        default:
            return refused(answer, origin: origin)
        }
    }

    private static func refused(_ answer: Answer, origin: String) -> Result<String, RenewalError> {
        let reason: RenewalFailure = (300..<400).contains(answer.status) ? .redirected : .refused
        return .failure(.Refused(reason: reason, message: "\(origin) refused to renew the sign-in: \(answer.message)"))
    }

    private struct Settlement {
        let result: Result<String, RenewalError>
        var orphan: Orphan?
    }

    private struct Orphan {
        let endpoint: String
        let token: String
        let hint: String
        let clientId: String

        var request: URLRequest? {
            try? formRequest(endpoint, [("token", token), ("token_type_hint", hint), ("client_id", clientId)])
        }
    }

    // Writes only while this renewal holds the lease and the kept refresh token is still the one it sent. Otherwise
    // the token another holder wrote is the answer, or, with the sent token still kept, the renewal is unavailable.
    private static func written(
        sent: String, place: SignInPlace, lease: RenewalLease,
        _ write: (KeptSignIn) -> Result<String, RenewalError>
    ) -> Result<String, RenewalError> {
        do {
            let decided = try lease.whileHeld { () throws -> Result<String, RenewalError>? in
                guard let current = try place.read(), current.refreshToken == sent else { return nil }
                return write(current)
            }
            if let decided = decided ?? nil { return decided }
            return settledElsewhere(sent: sent, place: place)
        } catch {
            return .failure(.Unavailable(message: "the keychain could not be read: \(error)"))
        }
    }

    private static func settledElsewhere(sent: String, place: SignInPlace) -> Result<String, RenewalError> {
        do {
            guard let current = try place.read() else {
                return .failure(.Ended(message: "the app is no longer signed in to \(place.account)"))
            }
            // The lease was lost with the sent refresh token still kept, so nothing renewed the sign-in and its
            // access token is the one the server refused.
            guard current.refreshToken != sent else {
                return .failure(.Unavailable(message: "the renewal of the sign-in to \(place.account) lost its lease"))
            }
            return .success(current.accessToken)
        } catch {
            return .failure(.Unavailable(message: "the keychain could not be read: \(error)"))
        }
    }

    private func read(_ place: SignInPlace) throws(RenewalError) -> KeptSignIn? {
        do {
            return try place.read()
        } catch {
            throw .Unavailable(message: "the keychain could not be read: \(error)")
        }
    }
}

private final class Pending: Sendable {
    private struct State {
        var task: URLSessionDataTask?
        var expired = false
    }

    private let state = Mutex(State())

    // Resumed under the lock `expire()` takes, so a task the expiry cancels was never resumed or is already on its
    // way.
    func start(_ task: URLSessionDataTask) -> Bool {
        state.withLock { state in
            guard !state.expired else { return false }
            state.task = task
            task.resume()
            return true
        }
    }

    func expire() {
        let task = state.withLock { state in
            state.expired = true
            return state.task
        }
        task?.cancel()
    }
}

private final class Settled: Sendable {
    private let result = Mutex<Result<String, RenewalError>?>(nil)
    private let done = DispatchSemaphore(value: 0)

    func set(_ settled: Result<String, RenewalError>) {
        result.withLock { $0 = settled }
        done.signal()
    }

    func wait(_ limit: Duration) -> Result<String, RenewalError>? {
        guard done.wait(timeout: .now() + limit.seconds) == .success else { return nil }
        return result.withLock { $0 }
    }
}

// Where the system can suspend an app as soon as it leaves the screen, a request cut off mid-flight leaves the lease
// to lapse with the refresh token sent, and another process would send it again.
final class BackgroundActivity: Sendable {
    private let ended = DispatchSemaphore(value: 0)

    private init() {}

    static func begin(_ reason: String, onExpiry: @escaping @Sendable () -> Void) -> BackgroundActivity? {
        let activity = BackgroundActivity()
        #if os(macOS)
        return activity
        #else
        let started = DispatchSemaphore(value: 0)
        let granted = Mutex<Bool?>(nil)
        ProcessInfo.processInfo.performExpiringActivity(withReason: reason) { expired in
            if !expired {
                granted.withLock { $0 = true }
                started.signal()
                activity.ended.wait()
                return
            }
            let refused = granted.withLock { granted in
                guard granted == nil else { return false }
                granted = false
                return true
            }
            if refused { started.signal() } else { onExpiry() }
        }
        started.wait()
        return granted.withLock { $0 } == true ? activity : nil
        #endif
    }

    func end() {
        ended.signal()
    }
}
