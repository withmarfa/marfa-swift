import Foundation
import Marfa

/// Where an instance's link to Marfa Cloud stands.
public struct CloudLink: Sendable, Hashable {
    public struct Ended: Sendable, Hashable {
        /// Why the link ended, such as `unlinked_by_service`.
        public let reason: String
        public let endedAt: Date?
    }

    /// The code the owner approves on Marfa Cloud while ``state`` is `.linking`.
    public struct Approval: Sendable, Hashable {
        public let userCode: String
        public let approvalURL: URL
        public let expiresAt: Date
        public let socketUnavailable: Bool
    }

    public struct Connector: Sendable, Hashable {
        public let state: CloudConnectorState
        public let reason: CloudConnectorReason?
        public let since: Date
    }

    public struct SignInAddress: Sendable, Hashable {
        /// What the owner does to move the address after the link, as one confirmed change.
        public struct NextStep: Sendable, Hashable {
            public let address: URL
            /// The command that makes the same change.
            public let command: String
        }

        public let state: CloudSignInAddressState
        public let address: URL
        public let failureReason: String?
        public let nextStep: NextStep?
    }

    public struct Failure: Sendable, Hashable {
        public let reason: CloudLinkFailure
        public let message: String?
    }

    public let state: CloudLinkState
    /// Whether Marfa Cloud was told the link ended, where that applies.
    public let serviceTold: Bool?
    public let ended: Ended?
    public let approval: Approval?
    public let name: String?
    public let address: URL?
    public let linkedAt: Date?
    public let connector: Connector?
    public let signInAddress: SignInAddress?
    public let failure: Failure?
}

/// What linking does to the sign-in address.
public enum CloudSignInAddressChoice: String, Sendable, Hashable {
    /// Moves the address to the Marfa Cloud one once linked, which asks for confirmation.
    case move
    case keep
}

extension Server {
    /// Where the link to Marfa Cloud stands.
    ///
    /// Needs `config.manage`.
    public func cloudLink(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> CloudLink {
        let data = try await send("GET", "/cloud/link", timeout: timeout)
        return try connectorParse("the link to Marfa Cloud", data, CloudLink.init)
    }

    /// Starts linking to Marfa Cloud and answers the code to approve there.
    ///
    /// Needs `config.manage`.
    ///
    /// Throws ``OwnerRefusal/cloudLinkExists``, ``OwnerRefusal/cloudUnavailable(reason:)``,
    /// ``OwnerRefusal/noPublicListener`` and, for a move of the sign-in address that was not confirmed,
    /// ``OwnerRefusal/signInAddressChangeUnconfirmed(consequences:)``.
    public func startCloudLink(
        signInAddress: CloudSignInAddressChoice? = nil, confirmingSignInAddressChange: Bool = false,
        expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> CloudLink {
        var body = JSONObject()
        if let signInAddress { body["sign_in_address"] = .string(signInAddress.rawValue) }
        if confirmingSignInAddressChange { body["confirm_sign_in_address_change"] = .bool(true) }
        let data = try await ownerWrite(
            "POST", "/cloud/link", body: .object(body), instanceID: instanceID, timeout: timeout)
        return try connectorParse("the start of a link to Marfa Cloud", data, CloudLink.init)
    }

    /// Ends the link, or cancels one that is linking, and tells Marfa Cloud.
    ///
    /// Needs `config.manage`.
    ///
    /// Where the sign-in address is the Marfa Cloud one, it moves back to the one before, which asks for
    /// confirmation as ``startCloudLink(signInAddress:confirmingSignInAddressChange:expecting:timeout:)`` says.
    /// Answers whether Marfa Cloud was told.
    @discardableResult
    public func unlinkCloud(
        confirmingSignInAddressChange: Bool = false, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> Bool? {
        let data = try await ownerWrite(
            "DELETE", "/cloud/link",
            query: confirmingSignInAddressChange
                ? [URLQueryItem(name: "confirm_sign_in_address_change", value: "true")] : [],
            instanceID: instanceID, timeout: timeout)
        return try connectorParse("the end of the link to Marfa Cloud", data) { try $0.optionalFlag("service_told") }
    }
}

extension CloudLink {
    fileprivate init(_ object: JSONObject) throws {
        func address(_ text: String) throws -> URL {
            guard let url = URL(string: text), url.scheme != nil else { throw ConnectorReadFault() }
            return url
        }
        self.init(
            state: .init(rawValue: try object.text("state")), serviceTold: try object.optionalFlag("service_told"),
            ended: try object.optionalObject("ended").map {
                Ended(reason: try $0.text("reason"), endedAt: try $0.optionalDate("ended_at"))
            },
            approval: try object.optionalObject("linking").map {
                Approval(
                    userCode: try $0.text("user_code"), approvalURL: try address(try $0.text("approval_url")),
                    expiresAt: try $0.date("expires_at"),
                    socketUnavailable: try $0.optionalFlag("socket_unavailable") ?? false)
            },
            name: try object.optionalText("name"), address: try object.optionalText("address").map(address),
            linkedAt: try object.optionalDate("linked_at"),
            connector: try object.optionalObject("connector").map {
                Connector(
                    state: .init(rawValue: try $0.text("state")),
                    reason: try $0.optionalText("reason").map(CloudConnectorReason.init(rawValue:)),
                    since: try $0.date("since"))
            },
            signInAddress: try object.optionalObject("sign_in_address").map {
                SignInAddress(
                    state: .init(rawValue: try $0.text("state")), address: try address(try $0.text("address")),
                    failureReason: try $0.optionalObject("failure")?.text("reason"),
                    nextStep: try $0.optionalObject("next_step").map { step in
                        SignInAddress.NextStep(
                            address: try address(
                                try step.object("request").object("body").text("sign_in_address")),
                            command: try step.text("command"))
                    })
            },
            failure: try object.optionalObject("failure").map {
                Failure(reason: .init(rawValue: try $0.text("reason")), message: try $0.optionalText("message"))
            })
    }
}
