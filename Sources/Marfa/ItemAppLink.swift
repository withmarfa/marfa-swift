import Foundation

/// An item's `marfa://` link, Marfa's `app_url`: `marfa://<instance id>/<item id>`.
///
/// Parsing is strict byte for byte, because Foundation may normalize a URL before it reaches an app: both IDs are
/// lowercase, the item ID is a UUIDv7, and nothing follows it, not a slash, a query or a fragment. Only the scheme
/// ignores case. Check the serialized text, never the parts of a `URL`.
public struct ItemAppLink: Sendable, Hashable {
    /// The Marfa the item is in, as `GET /` names it: a lowercase UUID.
    public let instanceID: String
    /// The item's ID, a lowercase UUIDv7.
    public let itemID: String

    /// The link to `itemID` in the Marfa `instanceID` names, or `nil` unless the first is a lowercase UUID and the
    /// second an item ID.
    public init?(instanceID: String, itemID: String) {
        guard LinkText.isUUID(Array(instanceID.utf8)), ItemID.isValid(itemID) else { return nil }
        self.instanceID = instanceID
        self.itemID = itemID
    }

    /// The link `url` spells, or `nil` where `url.absoluteString` is not exactly such a link.
    ///
    /// Foundation writes a Unicode host in punycode, so a `URL` made from one reads as its punycode origin, where
    /// ``init(parsing:)`` refuses the same text.
    public init?(_ url: URL) {
        self.init(parsing: url.absoluteString)
    }

    /// The link `text` spells, or `nil` where it is anything else.
    public init?(parsing text: String) {
        let bytes = Array(text.utf8)
        let prefix = Array("marfa://".utf8)
        let slash = prefix.count + LinkText.uuidLength
        guard bytes.count == slash + 1 + LinkText.uuidLength,
            zip(bytes, prefix).allSatisfy({ LinkText.lowercased($0) == $1 }),
            bytes[slash] == UInt8(ascii: "/")
        else { return nil }
        let instance = String(decoding: bytes[prefix.count..<slash], as: UTF8.self)
        let item = String(decoding: bytes[(slash + 1)...], as: UTF8.self)
        self.init(instanceID: instance, itemID: item)
    }

    /// The link as Marfa writes it, with the scheme in lowercase.
    public var url: URL {
        guard let url = URL(string: "marfa://\(instanceID)/\(itemID)") else {
            preconditionFailure("both IDs were checked at init")
        }
        return url
    }
}

/// An item's web link, Marfa's `web_url`: `<origin>/i/<item id>`, with an `http` or `https` origin.
///
/// Parsing is as strict as for ``ItemAppLink``: no user, path, query, fragment, trailing slash or percent-encoding,
/// and the item ID a lowercase UUIDv7. The scheme and host ignore case, and the origin is kept as
/// `scheme://host[:port]` in lowercase, with the scheme's default port left out.
public struct ItemWebLink: Sendable, Hashable {
    /// The origin of the sign-in address the link was made from.
    public let origin: String
    /// The item's ID, a lowercase UUIDv7.
    public let itemID: String

    /// The link to `itemID` at `origin`, or `nil` unless `origin` is an `http` or `https` origin and `itemID` an item
    /// ID.
    public init?(origin: String, itemID: String) {
        guard let origin = Self.origin(origin), ItemID.isValid(itemID) else { return nil }
        self.origin = origin
        self.itemID = itemID
    }

    /// The link `url` spells, or `nil` where `url.absoluteString` is not exactly such a link.
    ///
    /// Foundation writes a Unicode host in punycode, so a `URL` made from one reads as its punycode origin, where
    /// ``init(parsing:)`` refuses the same text.
    public init?(_ url: URL) {
        self.init(parsing: url.absoluteString)
    }

    /// The link `text` spells, or `nil` where it is anything else.
    public init?(parsing text: String) {
        let marker = "/i/"
        let tail = marker.utf8.count + LinkText.uuidLength
        let bytes = Array(text.utf8)
        guard bytes.count > tail else { return nil }
        let split = bytes.count - tail
        guard Array(bytes[split..<(split + marker.utf8.count)]) == Array(marker.utf8) else { return nil }
        self.init(
            origin: String(decoding: bytes[..<split], as: UTF8.self),
            itemID: String(decoding: bytes[(split + marker.utf8.count)...], as: UTF8.self))
    }

    /// The link as Marfa writes it.
    public var url: URL {
        guard let url = URL(string: "\(origin)/i/\(itemID)") else {
            preconditionFailure("the origin and ID were checked at init")
        }
        return url
    }

    private static func origin(_ text: String) -> String? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-:[]/")
        guard text.allSatisfy(allowed.contains), let separator = text.range(of: "://") else { return nil }
        let authority = text[separator.upperBound...]
        guard !authority.isEmpty, !authority.contains("/"), let url = URL(string: text), url.user() == nil,
            url.query() == nil, url.fragment() == nil, url.path().isEmpty
        else { return nil }
        if let colon = authority.lastIndex(of: ":"), !authority.hasSuffix("]") {
            let port = authority[authority.index(after: colon)...]
            guard !port.isEmpty, port.count <= 5, let number = Int(port), (1...65535).contains(number),
                port.first != "0"
            else { return nil }
        }
        return Marfa.origin(of: url)
    }
}

private enum LinkText {
    static let uuidLength = 36
    static let hyphens: Set<Int> = [8, 13, 18, 23]

    // Groups of 8, 4, 4, 4 and 12 lowercase hexadecimal digits joined by hyphens.
    static func isUUID(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == uuidLength else { return false }
        for (index, byte) in bytes.enumerated() {
            if hyphens.contains(index) {
                guard byte == UInt8(ascii: "-") else { return false }
            } else {
                guard
                    (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                        || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
                else { return false }
            }
        }
        return true
    }

    static func lowercased(_ byte: UInt8) -> UInt8 {
        (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte + 32 : byte
    }
}
