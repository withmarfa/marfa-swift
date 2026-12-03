import Foundation

/// The two addresses the server gives one item, worked out each time it answers and stored by neither.
public struct ItemLinks: Sendable, Hashable {
    /// The item's page at the instance's sign-in address, to share; it changes when the sign-in address moves.
    public let web: URL
    /// The item's address for apps on one device: `marfa://`, the instance's ID, then the item's ID; it stays the same
    /// when the sign-in address moves.
    public let app: URL

    public init(web: URL, app: URL) {
        self.web = web
        self.app = app
    }
}

extension Server {
    /// The web and app links of the item `id`, as the server answers them now.
    ///
    /// This only reads, and an item in Recently Deleted answers too.
    ///
    /// Throws:
    /// - ``MarfaError/invalid(message:)`` before a request is sent, unless `id` is a lowercase UUIDv7.
    /// - ``MarfaError/notFound(code:message:server:)`` for an item the server cannot read, or one that does not exist.
    /// - ``MarfaError/decoding(message:)`` for an answer whose web link is not an `http` or `https` address with a
    ///   host, or whose app link is not a `marfa://` address.
    public func itemLinks(of id: String, timeout: Duration = Server.defaultTimeout) async throws(MarfaError)
        -> ItemLinks
    {
        guard ItemID.isValid(id) else {
            throw .invalid(message: "an item's ID is a lowercase UUIDv7")
        }
        let data = try await send(
            "GET", "/items/\(Server.segment(id))", query: [URLQueryItem(name: "state", value: "any")],
            timeout: timeout)
        let wire: ItemLinksWire = try decode(data)
        guard let web = URL(string: wire.item.webUrl), let scheme = web.scheme?.lowercased(),
            scheme == "http" || scheme == "https", let host = web.host(), !host.isEmpty,
            let app = URL(string: wire.item.appUrl), app.scheme?.lowercased() == "marfa"
        else {
            throw .decoding(message: "\(origin) answered an item's links in a form this build cannot read")
        }
        return ItemLinks(web: web, app: app)
    }
}

private struct ItemLinksWire: Decodable {
    struct Item: Decodable {
        let webUrl: String
        let appUrl: String
        enum CodingKeys: String, CodingKey {
            case webUrl = "web_url"
            case appUrl = "app_url"
        }
    }
    let item: Item
}
