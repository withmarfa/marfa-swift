import AuthenticationServices
import SwiftUI

extension Authorization {
    /// Signs in through SwiftUI's `webAuthenticationSession` environment value.
    ///
    /// Throws as ``signIn(presentingFrom:prefersEphemeralWebBrowserSession:)`` does.
    @MainActor
    public func signIn(using session: WebAuthenticationSession) async throws -> Credential {
        try await signIn { url, scheme in try await Self.authenticate(url, scheme, session) }
    }

    /// Signs in through a setup link in SwiftUI's `webAuthenticationSession` environment value.
    ///
    /// Throws as ``signIn(throughSetupLink:presentingFrom:prefersEphemeralWebBrowserSession:)`` does.
    @MainActor
    public func signIn(throughSetupLink setupLink: URL, using session: WebAuthenticationSession) async throws
        -> Credential
    {
        try await signIn(setupLink: setupLink) { url, scheme in try await Self.authenticate(url, scheme, session) }
    }

    @MainActor
    private static func authenticate(_ url: URL, _ scheme: String, _ session: WebAuthenticationSession) async throws
        -> URL
    {
        do {
            return try await session.authenticate(
                using: url, callback: .customScheme(scheme), additionalHeaderFields: [:])
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            throw SignInError.canceled
        }
    }
}
