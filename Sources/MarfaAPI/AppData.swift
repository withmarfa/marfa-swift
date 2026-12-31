import Foundation
import Marfa

/// The owner's agreement to delete an app's data for good.
///
/// The deletion purges items and types instead of trashing them, so only a backup or export brings them back.
public enum PermanentDeletion: Sendable, Hashable {
    /// The owner was told it cannot be undone, and agreed.
    case ownerConfirmed
}

/// What happens to an app's data when the app is disconnected.
public enum AppDataOnDisconnect: Sendable, Hashable {
    case keep
    /// The items and types of every `app.<vendor>` namespace the app holds are deleted in the same write.
    case remove(PermanentDeletion)
}

/// How a deletion of an `app.<vendor>` namespace's data ended.
public struct AppDataRemoval: Sendable {
    public let vendor: String
    /// How many items the server answered as deleted, over every call.
    public let removedItems: Int
    public let removedTypes: Int
    /// How many items the last answer said are left.
    public let remainingItems: Int
    /// Why the deletion stopped while items were left, or `nil` where it did not stop early.
    ///
    /// The failed call may still have deleted a page, so ``removedItems`` and ``removedTypes`` are lower bounds and
    /// ``remainingItems`` may be too high.
    public let stoppedBy: MarfaError?

    public var isComplete: Bool { stoppedBy == nil && remainingItems == 0 }
}

/// What kind of app a grant is.
public enum AppGrantKind: Sendable, Hashable {
    case app
    case web
    case cli
    /// A kind this build does not know, as the server names it.
    case other(String)

    init(_ name: String) {
        switch name {
        case "app": self = .app
        case "web": self = .web
        case "cli": self = .cli
        default: self = .other(name)
        }
    }
}

/// An app's standing access: what the owner agreed to when the app signed in.
public struct AppGrant: Sendable, Hashable, Identifiable {
    public let id: String
    public let kind: AppGrantKind
    public let clientID: String
    public let clientName: String?
    public let origins: [String]
    /// The access the app holds, as OAuth scopes.
    public let scopes: [String]
    /// The `app.<vendor>` namespaces the app holds.
    public let vendors: [String]
    /// The grant's state, such as `active`; the server names it, and a revoked grant shows another.
    public let status: String
    public let grantedAt: Date
    public let lastUsedAt: Date?
}

/// What narrowing an app's grant did.
public struct NarrowedGrant: Sendable, Hashable {
    /// The access the app holds now.
    public let scopes: [String]
    /// How many keys the app made that held more than the new access, and were revoked.
    public let revokedKeys: Int
}

/// Who holds an `app.<vendor>` namespace.
public struct AppVendor: Sendable, Hashable {
    public let vendor: String
    /// The app that holds it, or `nil` while the owner does.
    public let clientID: String?
    public let softwareID: String?
    public let clientName: String?
    public let claimedAt: Date
}

/// The state of an item an app keeps.
public enum AppDataState: Sendable, Hashable {
    case active
    case archived
    case trashed
    /// A state this build does not know, as the server names it.
    case other(String)

    init(_ name: String) {
        switch name {
        case "active": self = .active
        case "archived": self = .archived
        case "trashed": self = .trashed
        default: self = .other(name)
        }
    }
}

/// An item type under an `app.<vendor>` namespace, with its items counted by state.
public struct AppVendorDataType: Sendable, Hashable {
    public let type: String
    public let active: Int
    public let archived: Int
    public let trashed: Int
}

/// An item an app keeps.
public struct AppVendorDataItem: Sendable, Hashable, Identifiable {
    public let id: String
    public let type: String
    public let version: Int
    public let name: String
    public let source: String
    public let state: AppDataState
    public let createdAt: Date
    public let webURL: URL
    public let appURL: URL
}

/// One page of what an app keeps.
public struct AppVendorDataPage: Sendable, Hashable {
    public let vendor: String
    public let clientID: String?
    /// Every type under the namespace, on each page.
    public let types: [AppVendorDataType]
    public let items: [AppVendorDataItem]
    /// Pass this as `after` for the next page; `nil` on the last.
    public let next: String?
}

extension Server {
    /// Every active app grant.
    ///
    /// Needs `grants.manage`.
    public func appGrants(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> [AppGrant] {
        let data = try await send("GET", "/grants", timeout: timeout)
        return try wholeList("the app grants", data) { grant in
            AppGrant(
                id: try grant.text("id"), kind: AppGrantKind(try grant.text("kind")),
                clientID: try grant.text("client_id"), clientName: try grant.optionalText("client_name"),
                origins: try grant.texts("origins"), scopes: try grant.texts("scopes"),
                vendors: try grant.texts("vendors"), status: try grant.text("status"),
                grantedAt: try grant.date("granted_at"), lastUsedAt: try grant.optionalDate("last_used_at"))
        }
    }

    /// Narrows an app's standing access to `scopes`, and answers what it holds now and how many of its keys went.
    ///
    /// `current` is the access the caller read the grant with. The server narrows nothing and throws
    /// ``OwnerRefusal/changedDuringCall`` when the grant holds other access by now, and refuses with
    /// ``MarfaError/forbidden(code:message:server:)`` a `scopes` that is wider than the grant. Tokens, refresh chains and
    /// keys the app made that reach beyond the new access end; the app may need to reconnect. Needs `grants.manage`.
    ///
    /// `instanceID` makes the server refuse with ``MarfaError/instanceChanged(message:server:)`` when another instance
    /// answers here, and narrow nothing.
    public func narrow(
        grant id: String, to scopes: [String], from current: [String], expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> NarrowedGrant {
        let path = "/grants/\(try ownerID(id, "a grant's ID"))"
        let body: JSONValue = ["scopes": .texts(scopes), "expected_scopes": .texts(current)]
        let data = try await ownerWrite("PATCH", path, body: body, instanceID: instanceID, timeout: timeout)
        return try connectorParse("a narrowed grant", data) {
            NarrowedGrant(scopes: try $0.texts("scopes"), revokedKeys: try $0.count("revoked_keys"))
        }
    }

    /// Disconnects the app whose grant is `id`: its tokens and consent end.
    ///
    /// `revokingKeys` also revokes every key the app made, and every key those keys made, but an owner's key.
    /// Removing `data` needs `items.purge`; the server refuses it with ``OwnerRefusal/bulkCapExceeded(cap:)`` while the
    /// app holds more than 1,000 items, and disconnects nothing, so delete each of the grant's `vendors` with
    /// ``removeAppData(vendor:_:expecting:timeout:)`` first. Needs `grants.manage`; throws ``OwnerRefusal/grantNotFound``.
    ///
    /// `instanceID` makes the server refuse with ``MarfaError/instanceChanged(message:server:)`` when another instance
    /// answers here, and disconnect nothing.
    @discardableResult
    public func disconnect(
        grant id: String, revokingKeys: Bool = false, data removal: AppDataOnDisconnect = .keep,
        expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> SignInEnding {
        let path = "/grants/\(try ownerID(id, "a grant's ID"))"
        let data = try await ownerWrite(
            "DELETE", path, query: Server.endingQuery(revokingKeys, removal), instanceID: instanceID, timeout: timeout)
        return try Server.ending(self, data)
    }

    /// Each `app.<vendor>` namespace and who holds it.
    ///
    /// Needs the owner's browser session or `grants.manage`.
    public func appVendors(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> [AppVendor] {
        let data = try await send("GET", "/app-vendors", timeout: timeout)
        return try connectorParse("the app vendors", data) { try $0.entries("data").map(Server.appVendor) }
    }

    /// Gives the namespace `vendor` to the client `clientID`.
    ///
    /// The client then registers types under it and reaches its items. Use it when the app that holds it has a new
    /// identity.
    ///
    /// Needs the owner's browser session or a `grants.manage` key the owner made.
    public func give(
        vendor: String, to clientID: String, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> AppVendor {
        let path = "/app-vendors/\(try ownerID(vendor, "a vendor namespace"))"
        let data = try await ownerWrite(
            "PUT", path, body: ["client_id": .string(clientID)], instanceID: instanceID, timeout: timeout)
        return try connectorParse("an app vendor", data, Server.appVendor)
    }

    /// A page of what an app keeps under the namespace `vendor` (`app.<vendor>`): its types with item counts by state,
    /// and its items in every state, oldest first.
    ///
    /// Send `next` as `after` for the next page; a page holds 1 to 200 items. Needs `grants.manage`, or the owner's
    /// browser session; an app's sign-in or a key also needs read on every type under the namespace. Throws
    /// ``OwnerRefusal/appVendorNotFound`` for a namespace no app or owner holds, and
    /// ``MarfaError/validation(code:message:details:server:)`` for a name that is not an `app.<vendor>` namespace.
    public func appData(
        vendor: String, after cursor: String? = nil, limit: Int? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> AppVendorDataPage {
        let path = "/app-vendors/\(try ownerID(vendor, "a vendor namespace"))/data"
        let query = try ownerPage(after: cursor, limit: limit, maximum: 200, "an app's items")
        let data = try await send("GET", path, query: query, timeout: timeout)
        return try connectorParse("an app's data", data) { page in
            AppVendorDataPage(
                vendor: try page.text("vendor"), clientID: try page.optionalText("client_id"),
                types: try page.entries("types").map {
                    AppVendorDataType(
                        type: try $0.text("type"), active: try $0.count("active"), archived: try $0.count("archived"),
                        trashed: try $0.count("trashed"))
                },
                items: try page.entries("data").map { item in
                    guard let web = URL(string: try item.text("web_url")),
                        let app = URL(string: try item.text("app_url"))
                    else { throw ConnectorReadFault() }
                    return AppVendorDataItem(
                        id: try item.text("id"), type: try item.text("type"), version: try item.count("version"),
                        name: try item.text("name"), source: try item.text("source"),
                        state: AppDataState(try item.text("state")), createdAt: try item.date("created_at"),
                        webURL: web, appURL: app)
                },
                next: try page.next())
        }
    }

    /// Deletes for good every item and type under the namespace `vendor`, in every state, the trash included.
    ///
    /// Items outside the namespace stay; an edge from one of them to a deleted item goes. It repeats until nothing is
    /// left, the server deleting 1,000 items a call.
    ///
    /// Throws when the first call fails, such as:
    /// - ``MarfaError/forbidden(code:message:server:)`` naming `items.purge`, `grants.manage` or `schema.write` as the
    ///   `required_scope`;
    /// - ``OwnerRefusal/typeInUse`` while a folder, view, webhook or table column outside the namespace names one of its
    ///   types.
    ///
    /// A later failure, cancellation included, is not thrown: check ``AppDataRemoval/isComplete`` and
    /// ``AppDataRemoval/stoppedBy``.
    ///
    /// `instanceID` makes the server refuse with ``MarfaError/instanceChanged(message:server:)`` when another instance
    /// answers here.
    public func removeAppData(
        vendor: String, _ confirmation: PermanentDeletion, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> AppDataRemoval {
        let path = "/app-vendors/\(try ownerID(vendor, "a vendor namespace"))/data"
        var removedItems = 0
        var removedTypes = 0
        var remainingItems: Int?
        while true {
            let page: (removed: Int, types: Int, remaining: Int)
            do throws(MarfaError) {
                if remainingItems != nil, Task.isCancelled {
                    throw MarfaError.canceled(message: "deleting the data of \(vendor) was canceled")
                }
                let data = try await ownerWrite("DELETE", path, instanceID: instanceID, timeout: timeout)
                page = try connectorParse("the removal of an app's data", data) {
                    (try $0.count("removed_items"), try $0.count("removed_types"), try $0.count("remaining_items"))
                }
            } catch {
                guard let remainingItems else { throw error }
                return AppDataRemoval(
                    vendor: vendor, removedItems: removedItems, removedTypes: removedTypes,
                    remainingItems: remainingItems, stoppedBy: error)
            }
            removedItems += page.removed
            removedTypes += page.types
            remainingItems = page.remaining
            if page.remaining == 0 {
                return AppDataRemoval(
                    vendor: vendor, removedItems: removedItems, removedTypes: removedTypes, remainingItems: 0,
                    stoppedBy: nil)
            }
            if page.removed == 0 {
                return AppDataRemoval(
                    vendor: vendor, removedItems: removedItems, removedTypes: removedTypes,
                    remainingItems: page.remaining,
                    stoppedBy: .invalid(
                        message: "the server deleted no item of \(vendor) while \(page.remaining) are left"))
            }
        }
    }

    private static func appVendor(_ object: JSONObject) throws -> AppVendor {
        AppVendor(
            vendor: try object.text("vendor"), clientID: try object.optionalText("client_id"),
            softwareID: try object.optionalText("software_id"), clientName: try object.optionalText("client_name"),
            claimedAt: try object.date("claimed_at"))
    }
}
