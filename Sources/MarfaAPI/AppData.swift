import Foundation
import Marfa
import MarfaTypes

/// The owner's agreement to delete an app's data for good.
///
/// The deletion purges items and types instead of trashing them, so only a backup or export brings them back.
public enum PermanentDeletion: Sendable, Hashable {
    /// The owner was told it cannot be undone, and agreed.
    case ownerConfirmed
}

/// What happens to an app's data when the app is disconnected.
public enum AppDataOnDisconnect: Sendable, Hashable {
    /// The app's items and types stay.
    case keep
    /// The items and types of every `app.<vendor>` namespace the app holds are deleted in the same write.
    case remove(PermanentDeletion)
}

/// How a deletion of an `app.<vendor>` namespace's data ended.
public struct AppDataRemoval: Sendable {
    public let vendor: String
    /// How many items the server answered as deleted, over every call.
    public let removedItems: Int
    /// How many types the server answered as deleted, over every call.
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

extension Client {
    /// A page of what an app keeps under the namespace `vendor` (`app.<vendor>`): its types with item counts by
    /// state, and its items in every state, the trash included, oldest first.
    ///
    /// Send the page's `nextCursor` as `cursor` for the next page. Needs `grants.manage`, or the owner's browser
    /// session; an app's own sign-in reads only its own namespaces. Throws ``MarfaError/notFound(code:message:server:)``
    /// for a namespace no app or owner holds, and ``MarfaError/validation(code:message:details:server:)`` for a name
    /// that is not an `app.<vendor>` namespace.
    public func appData(
        vendor: String, limit: Int? = nil, cursor: String? = nil
    ) async throws(MarfaError) -> Components.Schemas.AppVendorDataPage {
        try await answer("listAppVendorData") {
            try await listAppVendorData(path: .init(vendor: vendor), query: .init(limit: limit, cursor: cursor))
                .ok.body.json
        }
    }

    /// Deletes for good every item and type under the namespace `vendor`, in every state, the trash included.
    ///
    /// Items outside the namespace stay; an edge from one of them to a deleted item goes. The server deletes up to
    /// 1,000 items a call, so this repeats until nothing is left.
    ///
    /// Throws when the first call fails, such as:
    /// - ``MarfaError/forbidden(code:message:server:)`` naming `items.purge`, `grants.manage` or `schema.write` as the
    ///   `required_scope`;
    /// - `type_in_use` while a folder, view, webhook or table column outside the namespace names one of its types.
    ///
    /// A later failure, cancellation included, is not thrown: check ``AppDataRemoval/isComplete`` and
    /// ``AppDataRemoval/stoppedBy``.
    ///
    /// `instanceID` makes the server refuse with ``MarfaError/instanceChanged(message:server:)`` when another instance
    /// now answers at this address.
    public func removeAppData(
        vendor: String, _ confirmation: PermanentDeletion, expecting instanceID: String? = nil
    ) async throws(MarfaError) -> AppDataRemoval {
        var removedItems = 0
        var removedTypes = 0
        var remainingItems: Int?
        while true {
            let page: Components.Schemas.AppVendorDataRemoval
            do throws(MarfaError) {
                if remainingItems != nil, Task.isCancelled {
                    throw MarfaError.canceled(message: "deleting the data of \(vendor) was canceled")
                }
                page = try await answer("deleteAppVendorData") {
                    try await deleteAppVendorData(
                        path: .init(vendor: vendor), headers: .init(xMarfaInstanceId: instanceID)
                    ).ok.body.json
                }
            } catch {
                guard let remainingItems else { throw error }
                return AppDataRemoval(
                    vendor: vendor, removedItems: removedItems, removedTypes: removedTypes,
                    remainingItems: remainingItems, stoppedBy: error)
            }
            removedItems += page.removedItems
            removedTypes += page.removedTypes
            remainingItems = page.remainingItems
            if page.remainingItems == 0 {
                return AppDataRemoval(
                    vendor: vendor, removedItems: removedItems, removedTypes: removedTypes, remainingItems: 0,
                    stoppedBy: nil)
            }
            if page.removedItems == 0 {
                return AppDataRemoval(
                    vendor: vendor, removedItems: removedItems, removedTypes: removedTypes,
                    remainingItems: page.remainingItems,
                    stoppedBy: .invalid(
                        message: "the server deleted no item of \(vendor) while \(page.remainingItems) are left"))
            }
        }
    }

    /// Disconnects the app whose grant is `id`: its tokens and consent end.
    ///
    /// `revokingKeys` also revokes every key the app made, and every key those keys made, but an owner's key.
    /// Removing `data` needs `items.purge`; the server refuses it with ``MarfaError/validation(code:message:details:server:)``
    /// coded `bulk_cap_exceeded` while the app holds more than 1,000 items, and disconnects nothing, so delete each
    /// of the grant's `vendors` with ``removeAppData(vendor:_:expecting:)`` first. Needs `grants.manage`.
    public func disconnect(
        grant id: String, revokingKeys: Bool = false, data: AppDataOnDisconnect = .keep
    ) async throws(MarfaError) {
        _ = try await answer("revokeAppGrant") {
            try await revokeAppGrant(
                path: .init(id: id),
                query: .init(revokeKeys: revokingKeys ? true : nil, removeData: data.removes ? true : nil)
            ).ok
        }
    }

    /// Ends the sign-in `id` at once, even when it is this client's own.
    ///
    /// `revokingKeys` and `data` are as for ``disconnect(grant:revokingKeys:data:)``. The server refuses
    /// ``AppDataOnDisconnect/remove(_:)`` for a sign-in that is a browser or a key, and ends nothing. Needs
    /// `sign_ins.manage`. `instanceID` makes the server refuse with ``MarfaError/instanceChanged(message:server:)``
    /// when another instance now answers at this address.
    public func end(
        signIn id: String, revokingKeys: Bool = false, data: AppDataOnDisconnect = .keep,
        expecting instanceID: String? = nil
    ) async throws(MarfaError) {
        _ = try await answer("endSignIn") {
            try await endSignIn(
                path: .init(id: id),
                query: .init(revokeKeys: revokingKeys ? true : nil, removeData: data.removes ? true : nil),
                headers: .init(xMarfaInstanceId: instanceID)
            ).ok
        }
    }
}

extension AppDataOnDisconnect {
    fileprivate var removes: Bool {
        switch self {
        case .keep: false
        case .remove(.ownerConfirmed): true
        }
    }
}
