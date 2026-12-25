import Foundation
import Marfa
import MarfaTypes

/// How the server answered a request to change the owner's password.
///
/// Every case but ``changed`` leaves the password as it was; every other failure is thrown.
public enum PasswordChangeOutcome: Sendable, Hashable {
    /// The new password is in force. Every browser sign-in has ended; keys and apps keep their access.
    case changed
    /// The current password is wrong. It counts toward ``tooManyAttempts(retryAfterSeconds:)``.
    case currentPasswordWrong(message: String)
    /// The new password breaks the server's rules, such as a length of 8 to 128 characters.
    case newPasswordRefused(message: String)
    /// The credential lacks `requiredScope`, which is `sign_ins.manage`.
    case notPermitted(requiredScope: String?, message: String)
    /// Too many passwords were tried; try again after `retryAfterSeconds`, where the server says.
    case tooManyAttempts(retryAfterSeconds: UInt64?)
}

extension Client {
    /// Replaces the owner's password with `new` once `current` proves right.
    ///
    /// Needs `sign_ins.manage`. The server answers a wrong current password with the same `401` as a refused token, so
    /// this first makes one cheap call under the same permission, then sends the password once:
    /// - a `401` to the first is thrown as ``MarfaError/unauthorized(code:message:server:)``;
    /// - a `401` to the change is ``PasswordChangeOutcome/currentPasswordWrong(message:)``, as is a token that ends
    ///   between the two, uncounted by the server.
    ///
    /// A connection lost after the request left throws, and the password may or may not have changed.
    ///
    /// `instanceID` makes the server refuse with ``MarfaError/instanceChanged(message:server:)`` when another
    /// instance answers here, and change nothing.
    public func changePassword(from current: String, to new: String, expecting instanceID: String? = nil)
        async throws(MarfaError) -> PasswordChangeOutcome
    {
        _ = try Server.instanceHeaders(instanceID)
        do {
            _ = try await answer("listSignIns") { try await listSignIns().ok }
        } catch {
            if case .forbidden = error, let outcome = Self.outcome(of: error) { return outcome }
            throw error
        }
        let body = Operations.ReplaceOwnerPassword.Input.Body.JsonPayload(currentPassword: current, newPassword: new)
        do {
            _ = try await answer("replaceOwnerPassword") {
                try await replaceOwnerPassword(headers: .init(xMarfaInstanceId: instanceID), body: .json(body)).ok
            }
            return .changed
        } catch {
            if let outcome = Self.outcome(of: error) { return outcome }
            throw error
        }
    }

    private static func outcome(of error: MarfaError) -> PasswordChangeOutcome? {
        switch error {
        case .unauthorized(_, let message, _): .currentPasswordWrong(message: message)
        case .validation(let code, let message, _, _) where code == "validation_error":
            .newPasswordRefused(message: message)
        case .forbidden(_, let message, let server):
            .notPermitted(requiredScope: server?.details?.object?["required_scope"]?.string, message: message)
        case .rateLimited(_, _, let retryAfter, _): .tooManyAttempts(retryAfterSeconds: retryAfter)
        default: nil
        }
    }
}
