import Foundation
import Marfa

/// When an item went to the trash, and when Marfa may delete it for good.
public struct TrashDates: Sendable, Hashable {
    public let id: String
    /// `nil` for an item an archive restored to the trash without the time.
    public let trashedAt: Date?
    /// The time from which Marfa's cleanup may delete the item, not when it will.
    ///
    /// `nil` while the server's ``ConfigKey/trashRetentionDays`` is 0: nothing in the trash then expires by age.
    public let eligibleForDeletionAt: Date?
}

extension Server {
    /// The dates of each of these items that is in the trash, once each and in no set order.
    ///
    /// Needs `items.purge`. An item that is not in the trash, or that the credential cannot write, is left out.
    ///
    /// Each request asks for 50 items, and `timeout` applies to each. One that fails throws, whatever the others
    /// answered. An ID that is not a lowercase UUIDv7 throws ``MarfaError/invalid(message:)`` before any request.
    public func trashDates(ofItems ids: [String], timeout: Duration = Server.defaultTimeout)
        async throws(MarfaError) -> [TrashDates]
    {
        guard ids.allSatisfy(ItemID.isValid) else { throw .invalid(message: "an item's ID is a lowercase UUIDv7") }
        // `items/owner-trash-ids-bounds`
        let most = 50
        var unasked = Array(Set(ids))[...]
        var found: [TrashDates] = []
        while !unasked.isEmpty {
            let query = [
                URLQueryItem(name: "ids", value: unasked.prefix(most).joined(separator: ",")),
                URLQueryItem(name: "limit", value: String(most)),
            ]
            unasked = unasked.dropFirst(most)
            let data = try await send("GET", "/trash", query: query, timeout: timeout)
            found += try wholeList("the trash", data) {
                TrashDates(
                    id: try $0.text("id"), trashedAt: try $0.optionalDate("trashed_at"),
                    eligibleForDeletionAt: try $0.optionalDate("eligible_for_deletion_at"))
            }
        }
        return found
    }
}
