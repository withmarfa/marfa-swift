import Foundation

/// The access an app that looks after its owner's Marfa asks for at sign-in.
///
/// Every such app then asks for the same, so the approval page shows one request. The owner may approve fewer, and a
/// sign-in kept from an earlier version of the app holds only what that version asked for: ask the ``Credential`` with
/// ``Credential/grants(_:)`` for a permission, and look in ``Credential/scopes`` for a scope.
///
/// To ask for what a kept sign-in lacks, sign in again. An owner who then turns down everything new has declined: the
/// sign-in throws ``SignInError/denied``, and a kept sign-in stands. With none kept, such as after it expired, the app
/// stays signed out until the owner allows something new or disconnects it, while the server holds its approval.
public enum OwnerAccess {
    /// Read and write on every type but those under `system.`, `marfa.` and `app.`, plus `system.view` and `app.*`;
    /// every edge type; the details apps keep on items; the metadata of types and edge types; and the owner's profile.
    ///
    /// `extension.*` reaches the details any app or plugin keeps on an item, now or later: a read needs read access to
    /// the item's type too, and a change or a delete needs write access.
    ///
    /// Marfa before 0.0.183 refuses a device sign-in that asks for it, and leaves it out of a browser sign-in without
    /// asking the owner, so signing in again there does not give it.
    public static let scopes = [
        "content:read", "content:write",
        "system.view:read", "system.view:write",
        "app.*:read", "app.*:write",
        "edge.*:read", "edge.*:write",
        "extension.*:read", "extension.*:write",
        "metadata:write",
        "profile:write",
    ]

    /// Every instance permission an app may hold: all of ``InstancePermission``.
    public static let permissions: [InstancePermission] = [
        .auditRead, .backupsManage, .blobsManage, .configManage, .connectorsManage, .grantsManage,
        .instanceMaintain, .instanceRead, .itemsPurge, .keysManage, .keysMint, .schemaWrite, .signInsManage,
        .webhooksManage,
    ]
}

extension Authorization.Client {
    /// An owner's app asking for ``OwnerAccess``.
    public static func owner(name: String, redirect: URL? = nil, softwareId: String? = nil) -> Self {
        Self(
            name: name, redirect: redirect, scopes: OwnerAccess.scopes, softwareId: softwareId,
            permissions: OwnerAccess.permissions)
    }
}
