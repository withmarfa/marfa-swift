import Foundation

/// The owner a claim created.
public struct ClaimedOwner: Sendable, Hashable {
    public let id: String
    /// As the server stores it: trimmed and in lowercase.
    public let username: String
    public let email: String?
    /// The username where the claim gave no name.
    public let name: String
    public let createdAt: Date

    public init(id: String, username: String, email: String?, name: String, createdAt: Date) {
        self.id = id
        self.username = username
        self.email = email
        self.name = name
        self.createdAt = createdAt
    }
}

/// A field of the owner details a claim refused.
public enum OwnerClaimField: Sendable, Hashable {
    case username
    case password
    case name
    case email
    /// A field this build does not know, as the JSON pointer the server names it by.
    case other(String)

    init(path: String) {
        switch path {
        case "/username": self = .username
        case "/password": self = .password
        case "/name": self = .name
        case "/email": self = .email
        default: self = .other(path)
        }
    }
}

/// Why the server refused a claim, for the refusals an app tells apart.
///
/// No case creates an owner, and none repeats the password.
public enum OwnerClaimRefusal: Sendable, Hashable {
    /// The setup code is wrong, spent, replaced by a newer one or expired (401 `setup_proof_invalid`).
    ///
    /// Only the newest code works. Ask for a new one, as `marfa setup code` does on the server's machine.
    case setupCodeRefused
    /// The instance has an owner already, whatever the code (409 `owner_exists`).
    case alreadyClaimed
    /// The owner details break the server's rules, with the message for each field (400 `validation_error`).
    case invalidDetails([FieldMessage])
    /// Too many setup codes were tried from this address (429 `rate_limited`); try again after `retryAfterSeconds`,
    /// where the server says.
    case rateLimited(retryAfterSeconds: UInt64?)
    /// The claim came from off the instance's machine and the instance has no sign-in address (403 `forbidden`).
    ///
    /// Claim from the server's own machine, or have the host set `MARFA_CLAIM_ADDRESS` first.
    case needsSignInAddress

    public struct FieldMessage: Sendable, Hashable {
        public let field: OwnerClaimField
        public let message: String

        public init(field: OwnerClaimField, message: String) {
            self.field = field
            self.message = message
        }
    }
}

extension MarfaError {
    /// What a claim was refused for, or `nil` for every other error, such as a lost connection.
    ///
    /// A 429 from any call gives ``OwnerClaimRefusal/rateLimited(retryAfterSeconds:)``, so use it on a claim's error only.
    public var ownerClaimRefusal: OwnerClaimRefusal? {
        switch self {
        case .unauthorized("setup_proof_invalid", _, _): return .setupCodeRefused
        case .server(409, "owner_exists", _, _, _): return .alreadyClaimed
        case .forbidden("forbidden", _, _): return .needsSignInAddress
        case .rateLimited(_, _, let retryAfter, _): return .rateLimited(retryAfterSeconds: retryAfter)
        case .validation("validation_error", _, _, let answer):
            let errors = answer?.details?.object?["errors"]?.array ?? []
            let fields = errors.compactMap { entry -> OwnerClaimRefusal.FieldMessage? in
                guard let path = entry.object?["path"]?.string else { return nil }
                return .init(
                    field: OwnerClaimField(path: path), message: entry.object?["message"]?.string ?? "")
            }
            return fields.isEmpty ? nil : .invalidDetails(fields)
        default: return nil
        }
    }
}

extension Server {
    /// Claims an unclaimed Marfa for its first owner, with the setup code its host logs, and answers the owner.
    ///
    /// The call sends no `Authorization` header, whatever the server was made from, and no `Origin`, so the server sets
    /// no browser session. It neither logs nor keeps `password`. A claim is made once: the instance then
    /// refuses every other with ``OwnerClaimRefusal/alreadyClaimed``.
    ///
    /// Throws a ``MarfaError``, which ``MarfaError/ownerClaimRefusal`` tells apart. A connection lost after the request
    /// left throws ``MarfaError/network(message:)`` and the owner may or may not exist: read
    /// ``health(timeout:)``'s `claimed`, then sign in, rather than claim again.
    ///
    /// - Parameters:
    ///   - username: 1 to 64 letters `a` to `z`, numbers, dots, dashes and underscores; the server stores it in lowercase.
    ///   - name: The display name; none or a blank one gives the owner their username.
    ///   - email: An address that plays no part in signing in; none sets none.
    ///   - code: The setup code of 25 characters in five groups.
    @discardableResult
    public func claim(
        username: String, password: String, name: String? = nil, email: String? = nil, code: String,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ClaimedOwner {
        let body: Data
        do {
            body = try JSONEncoder().encode(ClaimBody(username, password, name, email, code))
        } catch {
            throw .invalid(message: "the owner details could not be written as json")
        }
        let data = try await send("POST", "/owner", body: body, timeout: timeout, anonymous: true)
        let wire: ClaimedOwnerWire = try decode(data)
        guard let created = ItemDate.parse(wire.createdAt)?.date else {
            throw .decoding(message: "\(origin) answered a claim with a time this build cannot read")
        }
        return ClaimedOwner(
            id: wire.id, username: wire.username, email: wire.email, name: wire.name, createdAt: created)
    }
}

private struct ClaimBody: Encodable {
    let username: String
    let password: String
    let name: String?
    let email: String?
    let code: String

    init(_ username: String, _ password: String, _ name: String?, _ email: String?, _ code: String) {
        self.username = username
        self.password = password
        self.name = name
        self.email = email
        self.code = code
    }
}

private struct ClaimedOwnerWire: Decodable {
    let id: String
    let username: String
    let email: String?
    let name: String
    let createdAt: String
    enum CodingKeys: String, CodingKey {
        case id, username, email, name
        case createdAt = "created_at"
    }
}
