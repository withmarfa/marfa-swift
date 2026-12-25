import Foundation
import Marfa
import MarfaTypes

/// A change to the addresses people reach the instance at.
///
/// Moving the sign-in address ends every browser sign-in and signs every app out, so make the change in steps:
///
/// 1. ``Client/check(_:)`` says what the change would do, writes nothing and answers an ``AddressChangeCheck``.
/// 2. Show the owner the check's `consequences` and, once they agree, ``Client/apply(_:expecting:)`` the check. The
///    server wants the owner signed in within the last fifteen minutes: a ``Server`` set up with
///    ``Server/confirming(from:prefersEphemeralWebBrowserSession:)`` signs them in again by itself, and a key is
///    refused with ``MarfaError/appSignInRequired(message:server:)``.
/// 3. Take the owner through `nextSteps` in order.
public struct AddressChange: Sendable, Hashable {
    /// Where people sign in, an origin with no path; ``SettingChange/clear`` makes it this computer's own address.
    public var signInAddress: SettingChange<String>?
    /// Every address people reach the instance at, each an origin with no path, always including the sign-in
    /// address; ``SettingChange/clear`` restores the server's default.
    public var addresses: SettingChange<[String]>?

    /// A field left `nil` is not sent, so the server keeps it as it is.
    public init(signInAddress: SettingChange<String>? = nil, addresses: SettingChange<[String]>? = nil) {
        self.signInAddress = signInAddress
        self.addresses = addresses
    }
}

/// What the server said a change to the addresses would do, with the change it said it about.
///
/// ``Client/apply(_:expecting:)`` makes exactly the change held here. Only ``Client/check(_:)`` makes one.
public struct AddressChangeCheck: Sendable, Hashable {
    public let change: AddressChange
    public let answer: Components.Schemas.AddressCheck
}

extension Client {
    /// What `change` would do, and whether its new sign-in address answers as this instance.
    ///
    /// Writes nothing. Needs `config.manage`. A change whose `answer.signInAddressCheck.passed` is `false` is refused when written,
    /// with the code `sign_in_address_check_failed`.
    public func check(_ change: AddressChange) async throws(MarfaError) -> AddressChangeCheck {
        let body = Components.Schemas.AddressCheckRequest(
            signInAddress: change.signInAddress.map(Self.nullable), addresses: change.addresses.map(Self.nullable))
        let checked = try await answer("checkAddressChange") {
            try await checkAddressChange(body: .json(body)).ok.body.json
        }
        return AddressChangeCheck(change: change, answer: checked)
    }

    /// Makes the change `check` holds, confirming a sign-in address move when the server asks, and answers the
    /// settings as stored.
    ///
    /// `instanceID` makes the server refuse with ``MarfaError/instanceChanged(message:server:)`` when another
    /// instance now answers at this address.
    public func apply(
        _ check: AddressChangeCheck, expecting instanceID: String? = nil
    ) async throws(MarfaError) -> Components.Schemas.InstanceConfig {
        _ = try Server.instanceHeaders(instanceID)
        let change = check.change
        let body = Operations.UpdateConfig.Input.Body.JsonPayload(
            addresses: change.addresses.map(Self.nullable), signInAddress: change.signInAddress.map(Self.nullable),
            confirmSignInAddressChange: check.answer.requiresConfirmation ? true : nil)
        return try await answer("updateConfig") {
            try await updateConfig(headers: .init(xMarfaInstanceId: instanceID), body: .json(body)).ok.body.json
        }
    }

    private static func nullable<Value: Codable & Hashable & Sendable>(_ change: SettingChange<Value>) -> MarfaNullable<
        Value
    > {
        switch change {
        case .set(let value): .value(value)
        case .clear: .null
        }
    }
}
