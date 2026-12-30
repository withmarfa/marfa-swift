import Testing

@testable import Marfa

@Suite struct OwnerAccessTests {
    // The server's scope grammar (`/catalog/permissions`): a content or type scope, an edge or extension scope, a metadata
    // or profile level, a permission, or `offline_access`.
    private static let level = "(read|write)"
    private static func grammar() -> [Regex<AnyRegexOutput>] {
        [
            "content:\(level)",
            "[a-z][a-z0-9_]*(\\.([a-z][a-z0-9_]*|\\*))*:\(level)",
            "edge\\.([a-z][a-z0-9_.]*|\\*):\(level)",
            "extension\\.([A-Za-z0-9_-]+(\\.[A-Za-z0-9_-]+)*|\\*):\(level)",
            "metadata(\\.(types|edge_types))?:\(level)",
            "profile(\\.(username|name|email|avatar))?:\(level)",
            "offline_access",
        ].map { try! Regex("^\($0)$") }
    }

    @Test func everyScopeIsInTheServersGrammar() {
        let grammar = Self.grammar()
        for scope in OwnerAccess.scopes {
            #expect(grammar.contains { scope.wholeMatch(of: $0) != nil }, "\(scope)")
        }
        #expect(Set(OwnerAccess.scopes).count == OwnerAccess.scopes.count)
    }

    @Test func theScopesNameEveryAreaAnOwnerConsoleNeeds() {
        let scopes = Set(OwnerAccess.scopes)
        for needed in [
            "content:read", "content:write", "edge.*:read", "edge.*:write", "system.view:read", "system.view:write",
            "app.*:read", "app.*:write", "extension.*:read", "extension.*:write", "metadata:write", "profile:write",
        ] {
            #expect(scopes.contains(needed), "\(needed)")
        }
    }

    @Test func thePermissionsDecideOnEveryPermissionAnAppMayHold() {
        #expect(Set(OwnerAccess.permissions) == Set(InstancePermission.allCases))
        #expect(Set(OwnerAccess.permissions).count == OwnerAccess.permissions.count)
        #expect(!OwnerAccess.permissions.map(\.rawValue).contains("connectors.host"))
    }

    @Test func aSignInAsksForAllOfItAndOfflineAccessOnce() {
        let client = Authorization.Client.owner(name: "Console", softwareId: "com.example.console")
        let asked = client.scope.split(separator: " ").map(String.init)
        #expect(Set(asked) == Set(OwnerAccess.scopes + OwnerAccess.permissions.map(\.rawValue) + ["offline_access"]))
        #expect(Set(asked).count == asked.count)
        #expect(client.name == "Console" && client.softwareId == "com.example.console")
    }
}
