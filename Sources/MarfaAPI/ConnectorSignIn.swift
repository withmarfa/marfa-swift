import AuthenticationServices
import Foundation
import Marfa
import SwiftUI

/// A sign-in to a connector's service, started for the owner's browser.
public struct ConnectorSignInStart: Sendable, Hashable, Identifiable {
    /// The sign-in's ID, which ``ConnectorSignInStatus/id`` names while this sign-in is the latest.
    public let id: String
    /// The provider's address to open in the owner's browser.
    public let url: URL
    /// When the sign-in ends if the owner's browser has not come back.
    public let expiresAt: Date
}

/// Where the latest sign-in to a plugin connector's service stands.
public struct ConnectorSignInStatus: Sendable, Hashable {
    public enum State: Sendable, Hashable {
        /// No sign-in was started.
        case notStarted
        /// The sign-in waits for the owner's browser.
        case pending
        /// The server stored the service's refresh token.
        case signedIn
        /// The sign-in ended any other way; ``ConnectorSignInStatus/reason`` says why.
        case failed
        /// The sign-in ended because the owner's browser did not come back in time.
        case expired
        /// A status this build does not know, as the server names it.
        case other(String)

        init(_ text: String) {
            switch text {
            case "none": self = .notStarted
            case "pending": self = .pending
            case "signed_in": self = .signedIn
            case "failed": self = .failed
            case "expired": self = .expired
            default: self = .other(text)
            }
        }
    }

    public let plugin: String
    public let state: State
    /// Why the sign-in failed, such as `invalid_client` or `access_denied`, or `nil` unless it failed.
    public let reason: String?
    /// The latest sign-in's ID, or `nil` where none was started.
    public let id: String?
    public let startedAt: Date?
    public let expiresAt: Date?
    /// When the owner's browser came back, or `nil` where it has not.
    public let endedAt: Date?
    /// Why the service refused the stored sign-in when the connector asked for an access token, such as
    /// `invalid_grant`, until a new sign-in finishes, or `nil` where it has not.
    public let refusedReason: String?
    public let refusedAt: Date?
}

/// How a sign-in to a connector's service through the sheet ended.
public struct ConnectorSignInOutcome: Sendable, Hashable {
    public let started: ConnectorSignInStart
    /// The status read that decided how the sign-in ended.
    public let status: ConnectorSignInStatus

    /// Whether a later sign-in, started elsewhere, replaced this one before it ended.
    public var isReplaced: Bool { status.id != started.id }
    /// Whether this sign-in stored the service's token.
    public var isSignedIn: Bool { !isReplaced && status.state == .signedIn }
}

extension Server {
    /// Starts a sign-in to the service of the plugin's connector, and answers the address to open in the owner's
    /// browser.
    ///
    /// Once the service's token is stored, the server sends the browser to `returnTo` with `signed_in` added to its
    /// query, or shows a page where `returnTo` is `nil`; a sign-in that fails shows a page.
    ///
    /// `returnTo` is a path, an address on the origin of the server's sign-in address, or for an app signed in through
    /// ``Authorization``, its registered redirect exactly. The server refuses another with
    /// ``MarfaError/validation(code:message:details:server:)``.
    ///
    /// A later start replaces this one. Throws ``ConnectorRefusal/signInNotDeclared(plugin:)`` and
    /// ``ConnectorRefusal/signInSettingsMissing(settings:)``. Needs `connectors.manage`.
    public func startConnectorSignIn(
        ofPlugin name: String, returningTo returnTo: String? = nil, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorSignInStart {
        let body = JSONObject(returnTo.map { [("return_to", JSONValue.string($0))] } ?? [])
        let data = try await connectorWrite(
            "POST", try Server.pluginPath(name, "/connector/sign-in"), body: .object(body), instanceID: instanceID,
            timeout: timeout)
        return try connectorParse("the connector's sign-in", data) { object in
            guard let url = URL(string: try object.text("url")) else { throw ConnectorReadFault() }
            return ConnectorSignInStart(id: try object.text("id"), url: url, expiresAt: try object.date("expires_at"))
        }
    }

    /// Where the latest sign-in to the service of the plugin's connector stands.
    ///
    /// Throws ``ConnectorRefusal/signInNotDeclared(plugin:)``. Needs `connectors.manage`.
    public func connectorSignIn(ofPlugin name: String, timeout: Duration = Server.defaultTimeout)
        async throws(MarfaError) -> ConnectorSignInStatus
    {
        let data = try await send("GET", try Server.pluginPath(name, "/connector/sign-in"), timeout: timeout)
        return try connectorParse("the connector's sign-in", data) { object in
            ConnectorSignInStatus(
                plugin: try object.text("plugin"), state: .init(try object.text("status")),
                reason: try object.optionalText("reason"), id: try object.optionalText("id"),
                startedAt: try object.optionalDate("started_at"), expiresAt: try object.optionalDate("expires_at"),
                endedAt: try object.optionalDate("ended_at"), refusedReason: try object.optionalText("refused_reason"),
                refusedAt: try object.optionalDate("refused_at"))
        }
    }

    /// Signs the owner in to the service of the plugin's connector in the system's web authentication session, shown
    /// over `anchor`, and answers how the sign-in ended.
    ///
    /// While the sheet shows, the status is read every few seconds, and the sheet closes early once the sign-in fails,
    /// expires or is replaced, or a read fails with an error that is not ``MarfaError/isTransient``, such as not found
    /// or forbidden. The outcome is read from the server, never from the address the sheet returns.
    ///
    /// Throws, before any request:
    /// - ``MarfaError/appSignInRequired(message:server:)`` for a server made from a key: open
    ///   ``ConnectorSignInStart/url`` from ``startConnectorSignIn(ofPlugin:returningTo:expecting:timeout:)`` instead.
    /// - ``MarfaError/invalid(message:)`` for a sign-in with no custom-scheme ``Authorization/Client/redirect``.
    /// - ``MarfaError/signedOut(origin:message:)`` when the app is no longer signed in.
    ///
    /// Throws ``MarfaError/canceled(message:)`` when the owner closes the sheet while the sign-in waits, or the task is
    /// canceled, which closes the sheet. Throws the error of a status read that is not ``MarfaError/isTransient``, and
    /// of the read made once the sheet ends or the sign-in's ``ConnectorSignInStart/expiresAt`` has passed. Needs
    /// `connectors.manage`.
    @MainActor
    public func signInConnector(
        ofPlugin name: String, presentingFrom anchor: ASPresentationAnchor,
        prefersEphemeralWebBrowserSession: Bool = false, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorSignInOutcome {
        try await signInConnector(
            ofPlugin: name, presentingFrom: anchor,
            prefersEphemeralWebBrowserSession: prefersEphemeralWebBrowserSession,
            expecting: instanceID, timeout: timeout, make: WebSession.system, watch: SignInWatch())
    }

    /// Signs the owner in to the service of the plugin's connector through SwiftUI's `webAuthenticationSession`
    /// environment value, and answers how the sign-in ended.
    ///
    /// The sheet is never closed early: the call waits until the browser returns to the app's redirect or the owner
    /// closes the sheet, then reads the outcome from the server. To close the sheet once the sign-in fails, expires or
    /// is replaced, use ``signInConnector(ofPlugin:presentingFrom:prefersEphemeralWebBrowserSession:expecting:timeout:)``.
    ///
    /// Throws before any request as that call does, and ``MarfaError/canceled(message:)`` when the owner closes the
    /// sheet while the sign-in waits. Canceling the task throws ``MarfaError/canceled(message:)`` without waiting for
    /// the sheet, which the system does not promise to close. Throws the error of the status read made once the sheet
    /// ends. Needs `connectors.manage`.
    @MainActor
    public func signInConnector(
        ofPlugin name: String, using session: WebAuthenticationSession, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorSignInOutcome {
        try await signInConnector(ofPlugin: name, expecting: instanceID, timeout: timeout, watch: nil) { url, scheme in
            do {
                return try await session.authenticate(
                    using: url, callback: .customScheme(scheme), additionalHeaderFields: [:])
            } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                throw SignInError.canceled
            }
        }
    }

    @MainActor
    func signInConnector(
        ofPlugin name: String, presentingFrom anchor: ASPresentationAnchor, prefersEphemeralWebBrowserSession: Bool,
        expecting instanceID: String?, timeout: Duration = Server.defaultTimeout, make: @escaping WebSession.Maker,
        watch: SignInWatch
    ) async throws(MarfaError) -> ConnectorSignInOutcome {
        try await signInConnector(ofPlugin: name, expecting: instanceID, timeout: timeout, watch: watch) {
            url, scheme in
            try await WebSession.present(
                url, scheme: scheme, anchor: anchor, ephemeral: prefersEphemeralWebBrowserSession, make: make)
        }
    }

    private enum SheetEnding: Sendable {
        case returned
        case closed
        case broke(MarfaError)
        case ended(ConnectorSignInStatus)
        case canceled
    }

    // With no `watch`, nothing but the browser's own answer ends the sheet.
    @MainActor
    func signInConnector(
        ofPlugin name: String, expecting instanceID: String?, timeout: Duration, watch: SignInWatch?,
        browser: @escaping @MainActor @Sendable (_ url: URL, _ scheme: String) async throws -> URL
    ) async throws(MarfaError) -> ConnectorSignInOutcome {
        _ = try Server.pluginPath(name)
        _ = try Server.instanceHeaders(instanceID)
        guard let credential else {
            throw .appSignInRequired(
                message: "a server made from a key has no redirect for the sheet to return to", server: nil)
        }
        let redirect = try await Self.registeredRedirect(of: credential)
        let start = try await startConnectorSignIn(
            ofPlugin: name, returningTo: redirect.text, expecting: instanceID, timeout: timeout)

        let first = FirstAnswer<SheetEnding>()
        let sheet = Task { @MainActor in
            guard !Task.isCancelled else {
                first.answer(.closed)
                return
            }
            do {
                _ = try await browser(start.url, redirect.scheme)
                first.answer(.returned)
            } catch SignInError.canceled, is CancellationError {
                first.answer(.closed)
            } catch SignInError.unavailable(let message) {
                first.answer(.broke(.network(message: message)))
            } catch {
                first.answer(.broke(.invalid(message: "the sign-in sheet failed: \(error)")))
            }
        }
        let watching = watch.map { watch in
            Task {
                if let ending = await self.watchConnectorSignIn(ofPlugin: name, start, watch, timeout: timeout) {
                    first.answer(ending)
                }
            }
        }
        let ending = await withTaskCancellationHandler {
            await first.value
        } onCancel: {
            first.answer(.canceled)
        }
        sheet.cancel()
        watching?.cancel()

        switch ending {
        case .canceled:
            throw .canceled(message: "the connector's sign-in was canceled before it ended")
        case .broke(let error):
            throw error
        case .ended(let status):
            return ConnectorSignInOutcome(started: start, status: status)
        case .returned:
            return ConnectorSignInOutcome(
                started: start, status: try await connectorSignIn(ofPlugin: name, timeout: timeout))
        case .closed:
            let status = try await connectorSignIn(ofPlugin: name, timeout: timeout)
            if status.id == start.id, status.state == .pending {
                throw .canceled(message: "the owner closed the connector's sign-in before it ended")
            }
            return ConnectorSignInOutcome(started: start, status: status)
        }
    }

    // Answers `nil` only once canceled. A read that may answer next time (a network failure, a `5xx`) is tried again,
    // until the sign-in's expiry and its grace have passed; then one more read answers, whatever it says.
    // The expiry is the server's lifetime counted on the device's monotonic clock: the two wall clocks may disagree.
    private func watchConnectorSignIn(
        ofPlugin name: String, _ start: ConnectorSignInStart, _ watch: SignInWatch, timeout: Duration
    ) async -> SheetEnding? {
        let begun = watch.now()
        var deadline: ContinuousClock.Instant?
        while true {
            do {
                try await Task.sleep(for: watch.every)
            } catch {
                return nil
            }
            let now = watch.now()
            let last = deadline.map { now >= $0 } ?? false
            do {
                let status = try await connectorSignIn(ofPlugin: name, timeout: timeout)
                if last || status.id != start.id || status.state == .failed || status.state == .expired {
                    return .ended(status)
                }
                if deadline == nil, let startedAt = status.startedAt, let expiresAt = status.expiresAt {
                    deadline = begun + .seconds(expiresAt.timeIntervalSince(startedAt)) + watch.grace
                }
            } catch {
                if Task.isCancelled { return nil }
                if last || !error.isTransient { return .broke(error) }
            }
        }
    }

    private static func registeredRedirect(of credential: Credential) async throws(MarfaError) -> (
        text: String, scheme: String
    ) {
        let kept: String?
        do {
            kept = try await Task.detached { try credential.registeredRedirect() }.value
        } catch SignInError.notSignedIn {
            throw .signedOut(origin: credential.server.absoluteString, message: "the app is no longer signed in")
        } catch {
            throw .noKeychain(message: "the app's sign-in could not be read: \(error)")
        }
        guard let kept, let scheme = URL(string: kept)?.scheme,
            !["http", "https"].contains(scheme.lowercased())
        else {
            throw .invalid(message: "the app's sign-in has no custom-scheme redirect for the sheet to return to")
        }
        return (kept, scheme)
    }
}

struct SignInWatch: Sendable {
    var every: Duration = .seconds(2)
    var grace: Duration = .seconds(30)
    var now: @Sendable () -> ContinuousClock.Instant = { .now }
}
