import AuthenticationServices
import Foundation
import SwiftUI
import Synchronization

/// How a ``Server`` shows the owner the sign-in page when the server asks them to confirm it is them.
struct Confirmation: Sendable {
    let browser: @MainActor @Sendable (_ authorize: URL, _ scheme: String) async throws -> URL
}

extension Server {
    /// This server, set to sign the owner in again when the server asks, and to send the call once more.
    ///
    /// Restoring a backup, moving the sign-in address and turning on `allow_private_addresses` need the owner to have
    /// signed in within the last few minutes. When the server answers such a call with
    /// `401 insufficient_user_authentication` (RFC 9470), a server set up here shows the system's web authentication
    /// session over `anchor` with the `max_age` the server names, keeps the new sign-in, and sends the call once more
    /// with it. The app shows nothing itself.
    ///
    /// Only one sheet shows at a time, however many calls are waiting, and a call that waited sends again with the
    /// sign-in the first one made. A second challenge for the same call throws
    /// ``MarfaError/confirmationRequired(maxAgeSeconds:message:server:)`` and starts no more sheets, and a sheet the
    /// person closes throws ``MarfaError/canceled(message:)``. A person who declines throws
    /// ``MarfaError/forbidden(code:message:server:)`` with the code `access_denied`. When a sign-in on another client
    /// is kept for the server while the sheet shows, in this process or another sharing the keychain, the
    /// confirmation is not kept and the call is not sent again: it throws
    /// ``MarfaError/confirmationRequired(maxAgeSeconds:message:server:)``, and calling again confirms once more, with
    /// the sign-in kept now.
    ///
    /// Has no effect on a server made from a key, which has no sign-in to renew: the server refuses it these calls
    /// with ``MarfaError/appSignInRequired(message:server:)``. Nor does it help a sign-in made with the device grant,
    /// which has no browser to return to.
    ///
    /// Where a write rests on what the app read, call ``confirmSignIn(maxAgeSeconds:)`` first, then read, then write:
    /// a call the server challenges here is sent again as it was, over any change made while the sheet showed.
    public func confirming(
        from anchor: @escaping @MainActor @Sendable () -> ASPresentationAnchor,
        prefersEphemeralWebBrowserSession: Bool = false
    ) -> Server {
        confirming { url, scheme in
            try await WebSession.present(
                url, scheme: scheme, anchor: anchor(), ephemeral: prefersEphemeralWebBrowserSession)
        }
    }

    /// As ``confirming(from:prefersEphemeralWebBrowserSession:)``, through SwiftUI's `webAuthenticationSession`
    /// environment value.
    public func confirming(using session: WebAuthenticationSession) -> Server {
        confirming { url, scheme in
            do {
                return try await session.authenticate(
                    using: url, callback: .customScheme(scheme), additionalHeaderFields: [:])
            } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                throw SignInError.canceled
            }
        }
    }

    func confirming(_ browser: @escaping @MainActor @Sendable (URL, String) async throws -> URL) -> Server {
        var server = self
        server.confirmation = Confirmation(browser: browser)
        return server
    }

    /// Has the owner confirm a recent sign-in now, through the sheet this server was set up with, and sends no call.
    ///
    /// The new sign-in is kept, and calls through this server, or any other server made from the same credential, are
    /// sent with it. With `maxAgeSeconds` of `0`, the owner signs in again however recently they did. A larger value
    /// lets the server accept a browser sign-in that is no older than that without asking the owner. The server
    /// challenges a call once the sign-in is more than 900 seconds old, so leave time for the write: a value near 900
    /// can be challenged again at once.
    ///
    /// Only one sheet shows at a time, this call's and a challenged call's alike.
    ///
    /// Throws ``MarfaError/appSignInRequired(message:server:)`` for a server made from a key,
    /// ``MarfaError/invalid(message:)`` for a server not set up with ``confirming(from:prefersEphemeralWebBrowserSession:)``
    /// or ``confirming(using:)``, ``MarfaError/confirmationRequired(maxAgeSeconds:message:server:)`` when the sign-in
    /// cannot be confirmed here, such as a sign-in made with the device grant, ``MarfaError/canceled(message:)`` when
    /// the owner closes the sheet, ``MarfaError/forbidden(code:message:server:)`` when they decline, and
    /// ``MarfaError/signedOut(origin:message:)`` when the app is no longer signed in.
    public func confirmSignIn(maxAgeSeconds: UInt64 = 0) async throws(MarfaError) {
        guard let credential else {
            throw .appSignInRequired(message: "An API key has no sign-in to confirm.", server: nil)
        }
        guard let confirmation else {
            throw .invalid(message: "set the server up with confirming before asking the owner to confirm")
        }
        let challenge = MarfaError.confirmationRequired(
            maxAgeSeconds: maxAgeSeconds, message: "the owner's sign-in could not be confirmed", server: nil)
        let gate = ConfirmationGate.shared
        await gate.enter()
        do {
            _ = try await Self.confirmed(
                since: nil, maxAge: maxAgeSeconds, credential: credential, confirmation: confirmation,
                challenge: challenge)
            await gate.leave()
        } catch {
            await gate.leave()
            throw error
        }
    }

    /// How many confirmed sign-ins this server's credential has had in this process, read before a request is sent.
    ///
    /// A call that the server challenges passes it to ``confirmedToken(since:challenge:)``, so a confirmed sign-in made
    /// since the request was sent counts and a renewal, which keeps the sign-in's old age, does not.
    package func confirmationMark() -> Int {
        credential.map { ConfirmedSignIns.shared.count(for: $0) } ?? 0
    }

    /// The token to send again after the server answered a request with `challenge`.
    ///
    /// Only a confirmed sign-in, this call's or another call's made since `since` was read, lets the call go on
    /// without a sheet: a token another call renewed has the sign-in's old age, so the server challenges it again.
    /// Throws `challenge` where nothing can answer it.
    package func confirmedToken(since mark: Int, challenge: MarfaError) async throws(MarfaError) -> String {
        guard case .confirmationRequired(let maxAge, _, _) = challenge, let credential, let confirmation else {
            throw challenge
        }
        let gate = ConfirmationGate.shared
        await gate.enter()
        do {
            let token = try await Self.confirmed(
                since: mark, maxAge: maxAge, credential: credential, confirmation: confirmation, challenge: challenge)
            await gate.leave()
            return token
        } catch {
            await gate.leave()
            throw error
        }
    }

    /// The access token of a confirmed sign-in: with `mark`, another call's made since it was read, and a new one
    /// otherwise.
    private static func confirmed(
        since mark: Int?, maxAge: UInt64?, credential: Credential, confirmation: Confirmation, challenge: MarfaError
    ) async throws(MarfaError) -> String {
        do {
            // A call that waited for the sheet sends again with what another call's confirmed sign-in kept.
            if let mark, ConfirmedSignIns.shared.count(for: credential) > mark,
                let kept = try await background({ try credential.accessToken() })
            {
                return kept
            }
            // With no age named, an age of none makes the server ask for a new sign-in whatever the old one's age.
            let signedIn = try await credential.reauthorization().signIn(
                maxAge: maxAge ?? 0, browser: confirmation.browser)
            guard let token = try await background({ try signedIn.accessToken() }) else {
                throw SignInError.notSignedIn
            }
            // A waiting call may go on with a sign-in asked for with no challenge only where the owner was asked just
            // now.
            if mark != nil || maxAge == 0 { ConfirmedSignIns.shared.record(for: credential) }
            return token
        } catch let error as MarfaError {
            throw error
        } catch SignInError.noRedirect, SignInError.keptSignInChanged {
            // After `keptSignInChanged` the keychain holds another client's sign-in, which has not confirmed.
            throw challenge
        } catch SignInError.canceled, is CancellationError {
            throw .canceled(message: "the owner closed the sign-in before confirming")
        } catch SignInError.denied {
            throw .forbidden(
                code: "access_denied", message: "the owner did not approve the sign-in", server: nil)
        } catch SignInError.notSignedIn {
            throw .signedOut(origin: credential.server.absoluteString, message: "the app is no longer signed in")
        } catch SignInError.unavailable(let message) {
            throw .network(message: message)
        } catch SignInError.discoveryTransport(let reason) {
            throw .network(message: reason.description)
        } catch {
            throw .invalid(message: "the owner's sign-in was not confirmed: \(error)")
        }
    }
}

/// How many sign-ins made with a `max_age` each credential has had, so a call can tell that another call confirmed
/// the owner since its request was sent.
private final class ConfirmedSignIns: Sendable {
    static let shared = ConfirmedSignIns()
    private let counts = Mutex<[Credential: Int]>([:])

    func count(for credential: Credential) -> Int { counts.withLock { $0[credential] ?? 0 } }
    func record(for credential: Credential) { counts.withLock { $0[credential, default: 0] += 1 } }
}

/// Lets one confirmation run at a time, whichever server asks.
private actor ConfirmationGate {
    static let shared = ConfirmationGate()
    private var held = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        guard held else {
            held = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func leave() {
        if waiting.isEmpty {
            held = false
        } else {
            waiting.removeFirst().resume()
        }
    }
}
