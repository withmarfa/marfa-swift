import AuthenticationServices
import Foundation
import SwiftUI
import Synchronization

struct Confirmation: Sendable {
    let browser: @MainActor @Sendable (_ authorize: URL, _ scheme: String) async throws -> URL
}

extension Server {
    /// Sets this server to sign the owner in again when the server asks, and to send the call once more.
    ///
    /// Restoring a backup, moving the sign-in address and turning on `allow_private_addresses` need a sign-in from the
    /// last few minutes. When the server answers such a call with `401 insufficient_user_authentication` (RFC 9470):
    /// - the system's web authentication session shows over `anchor` with the `max_age` the server names, the new
    ///   sign-in is kept, and the call is sent once more with it, with its whole `timeout` again;
    /// - only one sheet shows at a time, and a call that waited sends again with the sign-in the first one made.
    ///
    /// Throws:
    /// - ``MarfaError/confirmationRequired(maxAgeSeconds:message:server:)`` for a second challenge for the same call,
    ///   and for a sign-in on another client kept for the server while the sheet shows. The call is not sent again:
    ///   calling again confirms with the sign-in kept now.
    /// - ``MarfaError/canceled(message:)`` for a sheet the person closes.
    /// - ``MarfaError/forbidden(code:message:server:)`` with the code `access_denied` for a person who declines.
    ///
    /// It has no effect on a server made from a key, which the server refuses these calls with
    /// ``MarfaError/appSignInRequired(message:server:)``, or on a sign-in made with the device grant, which has no
    /// browser to return to.
    ///
    /// Where a write rests on what the app read, call ``confirmSignIn(maxAgeSeconds:)`` first, then read, then write: a
    /// call the server challenges here is sent again as it was, over any change made while the sheet showed.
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
    /// The new sign-in is kept, and calls through this server, or any other made from the same credential, send it.
    /// With `maxAgeSeconds` of `0`, the owner signs in again however recently they did; a larger value lets the server
    /// accept a browser sign-in no older than that. The server challenges a call once the sign-in is more than 900
    /// seconds old, so a value near 900 can be challenged again at once.
    ///
    /// Throws:
    /// - ``MarfaError/appSignInRequired(message:server:)`` for a server made from a key.
    /// - ``MarfaError/invalid(message:)`` for a server not set up with
    ///   ``confirming(from:prefersEphemeralWebBrowserSession:)`` or ``confirming(using:)``.
    /// - ``MarfaError/confirmationRequired(maxAgeSeconds:message:server:)`` when the sign-in cannot be confirmed here,
    ///   such as a sign-in made with the device grant.
    /// - ``MarfaError/canceled(message:)`` when the owner closes the sheet, and
    ///   ``MarfaError/forbidden(code:message:server:)`` when they decline.
    /// - ``MarfaError/signedOut(origin:message:)`` when the app is no longer signed in.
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

    // Counts confirmed sign-ins, not renewals: a renewal keeps the sign-in's old age, so the server challenges its
    // token again.
    package func confirmationMark() -> Int {
        credential.map { ConfirmedSignIns.shared.count(for: $0) } ?? 0
    }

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

    private static func confirmed(
        since mark: Int?, maxAge: UInt64?, credential: Credential, confirmation: Confirmation, challenge: MarfaError
    ) async throws(MarfaError) -> String {
        do {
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
            // A waiting call may go on with a sign-in asked for with no challenge only where the owner was asked now.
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

private final class ConfirmedSignIns: Sendable {
    static let shared = ConfirmedSignIns()
    private let counts = Mutex<[Credential: Int]>([:])

    func count(for credential: Credential) -> Int { counts.withLock { $0[credential] ?? 0 } }
    func record(for credential: Credential) { counts.withLock { $0[credential, default: 0] += 1 } }
}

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
