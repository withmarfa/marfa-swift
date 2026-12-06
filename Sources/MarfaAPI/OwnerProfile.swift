import Foundation
import Marfa

/// The owner's profile, as far as the credential can read it.
///
/// A field the credential has no read permission for is `nil`, as is an `email` the owner has not set.
public struct OwnerProfile: Sendable, Hashable {
    public let name: String?
    public let username: String?
    public let email: String?
    /// Where the avatar downloads from, or `nil` where the owner has none; read it with ``Server/ownerAvatar(timeout:)``.
    public let avatar: URL?
}

/// An image format the server accepts for the owner's avatar.
public enum AvatarFormat: Sendable, Hashable {
    case png
    case jpeg
    case webp

    /// The format of `data` by its first bytes, or `nil` for any other image or none.
    public init?(sniffing data: Data) {
        let head = [UInt8](data.prefix(12))
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            self = .png
        } else if head.starts(with: [0xFF, 0xD8, 0xFF]) {
            self = .jpeg
        } else if head.count == 12, head.starts(with: Array("RIFF".utf8)), Array(head[8...]) == Array("WEBP".utf8) {
            self = .webp
        } else {
            return nil
        }
    }

    /// The most bytes the server takes as an avatar.
    public static let maximumBytes = 2 * 1_048_576
}

/// The owner's avatar image.
public struct OwnerAvatar: Sendable, Hashable {
    public let data: Data
    public let format: AvatarFormat
}

extension Server {
    /// The owner's profile fields the credential can read.
    ///
    /// Each field needs its own profile read permission, so a credential with none gets an empty profile.
    public func ownerProfile(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> OwnerProfile {
        try profile(try await send("GET", "/profile", timeout: timeout))
    }

    /// Changes the owner's name, username or email, or removes the avatar, in one write, and answers the profile.
    ///
    /// Every field sent needs profile write permission. Pass `.clear` as `email` to remove it. Sending nothing to change
    /// throws ``MarfaError/invalid(message:)``. A username change needs no confirmation.
    public func updateOwnerProfile(
        name: String? = nil, username: String? = nil, email: Replacement<String>? = nil, removingAvatar: Bool = false,
        expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> OwnerProfile {
        var members = name.member("name") { .string($0) } + username.member("username") { .string($0) }
        members += Replacement.member(email, "email") { .string($0) }
        if removingAvatar { members.append(JSONMember(key: "avatar", value: .null)) }
        guard !members.isEmpty else { throw .invalid(message: "a profile update names something to change") }
        let data = try await ownerWrite(
            "PATCH", "/profile", body: .object(JSONObject(members: members)), instanceID: instanceID, timeout: timeout)
        return try profile(data)
    }

    /// The owner's avatar image.
    ///
    /// Needs profile read permission for the avatar.
    ///
    /// Throws ``MarfaError/notFound(code:message:server:)`` where the owner has none, and
    /// ``MarfaError/decoding(message:)`` for a body that is not a PNG, JPEG or WebP image.
    public func ownerAvatar(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> OwnerAvatar {
        let data = try await send("GET", "/profile/avatar", timeout: timeout)
        guard let format = AvatarFormat(sniffing: data) else {
            throw .decoding(message: "\(origin) answered the owner's avatar with something that is not an image")
        }
        return OwnerAvatar(data: data, format: format)
    }

    /// Makes `image` the owner's avatar, and answers the profile.
    ///
    /// The image is a PNG, JPEG or WebP of at most ``AvatarFormat/maximumBytes``. Anything else throws
    /// ``MarfaError/invalid(message:)`` and sends nothing. Needs profile write permission for the avatar.
    public func replaceOwnerAvatar(
        _ image: Data, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> OwnerProfile {
        guard AvatarFormat(sniffing: image) != nil else {
            throw .invalid(message: "an avatar is a PNG, JPEG or WebP image")
        }
        guard image.count <= AvatarFormat.maximumBytes else {
            throw .invalid(message: "an avatar is at most 2 MiB")
        }
        let headers = try Server.instanceHeaders(instanceID).merging(["Content-Type": "application/octet-stream"]) {
            $1
        }
        return try profile(
            try await send("PUT", "/profile/avatar", headers: headers, body: image, timeout: timeout))
    }

    private func profile(_ data: Data) throws(MarfaError) -> OwnerProfile {
        try connectorParse("the owner's profile", data) { object in
            OwnerProfile(
                name: try object.optionalText("name"), username: try object.optionalText("username"),
                email: try object.optionalText("email"),
                avatar: try object.optionalText("avatar").map {
                    guard let url = URL(string: $0) else { throw ConnectorReadFault() }
                    return url
                })
        }
    }
}
