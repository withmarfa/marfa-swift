import Foundation
import Marfa

extension Server {
    /// The groups of the saved view `id`, as the server counts them now, for an app with no working copy.
    ///
    /// The server answers as ``Items/groups(inView:timeZone:)`` does for the items the view lists to this sign-in, with
    /// `null` for the items that have no group. A view that groups nothing answers one `null` group. Date groups, and a
    /// relative date in the view's filter, follow the calendar of `timeZone`, or the device's when `nil`. Throws:
    /// - ``MarfaError/invalid(message:)`` before a request is sent, unless `id` is a lowercase UUIDv7, or where
    ///   `timeZone` is `nil` and the device's zone has no IANA name.
    /// - ``MarfaError/notFound(code:message:server:)`` for a view that does not exist or that this sign-in cannot read.
    /// - ``MarfaError/forbidden(code:message:server:)`` coded `edge_type_not_permitted` for a view that groups by an
    ///   edge type this sign-in cannot read.
    public func groups(
        ofView id: String, timeZone: TimeZone? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> [ViewGroup] {
        guard ItemID.isValid(id) else {
            throw .invalid(message: "a view's ID is a lowercase UUIDv7")
        }
        let zone = if let timeZone { timeZone.identifier } else { try Server.deviceTimeZone }
        let query = [URLQueryItem(name: "time_zone", value: zone)]
        let data = try await send("GET", "/views/\(Server.segment(id))/groups", query: query, timeout: timeout)
        do {
            return try JSONDecoder().decode(ViewGroupsWire.self, from: data).groups.map {
                ViewGroup(key: $0.key, count: $0.count)
            }
        } catch {
            throw .decoding(message: "\(origin) answered a view's groups in a form this build cannot read")
        }
    }
}

private struct ViewGroupsWire: Decodable {
    struct Group: Decodable {
        let key: JSONValue
        let count: UInt64
    }
    let groups: [Group]
}
