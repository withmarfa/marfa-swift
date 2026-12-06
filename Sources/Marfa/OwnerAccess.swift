import Foundation

/// The access an app that looks after its owner's Marfa asks for at sign-in.
///
/// Every such app then asks for the same, so the approval page shows one request. The owner may approve fewer:
/// ask the ``Credential`` with ``Credential/grants(_:)``.
public enum OwnerAccess {
    /// Read and write on every type but those under `system.`, `marfa.` and `app.`, plus `system.view` and `app.*`;
    /// every edge type; the metadata of types and edge types; and the owner's profile.
    public static let scopes = [
        "content:read", "content:write",
        "system.view:read", "system.view:write",
        "app.*:read", "app.*:write",
        "edge.*:read", "edge.*:write",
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
