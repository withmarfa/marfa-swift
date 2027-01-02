import Foundation
import Marfa

/// An installed plugin.
public struct Plugin: Sendable, Hashable, Identifiable {
    public let name: String
    public let title: String
    public let description: String
    /// An Iconify ID.
    public let mark: String
    public let maker: String
    public let marfa: PluginVersion
    public let version: PluginVersion
    /// The IDs of the types the plugin installed, at any version.
    public let types: [String]
    public let edgeTypes: [String]
    /// The connector the installed version's bundle declares, or `nil`.
    public let connector: PluginBundleContents.ConnectorDefinition?
    /// The ID of the host the connector is assigned to, or `nil`.
    public let connectorHost: String?
    /// The SHA-256 of the bundle's bytes as the install received them, in lowercase hexadecimal.
    public let fingerprint: String
    public let installedAt: Date
    /// The sign-in that first installed the plugin, or `nil` where the server does not know.
    public let installedBy: ItemSnapshot.Writer?
    public let updatedAt: Date

    public var id: String { name }
}

/// What removing a plugin removed and what it kept.
public struct PluginRemoval: Sendable, Hashable {
    public struct RemovedConnector: Sendable, Hashable {
        public let source: String
        /// The ID of the connector's key the server revoked, or `nil` where none stood.
        public let keyID: String?
        /// The IDs of the registrations under the source that the server deleted.
        public let registrations: [String]
    }

    public struct KeptConnector: Sendable, Hashable {
        public let source: String
        /// Whether the source keeps a state document, for the plugin's connector when it is installed again.
        public let hasState: Bool
        public let agreements: Int
        public let purgedLinks: Int
    }

    public let name: String
    public let version: PluginVersion
    /// What the server removed of the connector, or `nil` for a plugin with none.
    public let removedConnector: RemovedConnector?
    /// The types that stay with their items and provenance.
    public let keptTypes: [String]
    public let keptEdgeTypes: [String]
    /// What stays of the connector with its source, or `nil` for a plugin with none.
    ///
    /// ``Server/deleteKeptConnectorSource(_:expecting:timeout:)`` deletes it.
    public let keptConnector: KeptConnector?
}

extension Server {
    /// Every installed plugin, by name, in one answer.
    public func plugins(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> [Plugin] {
        let data = try await send("GET", "/plugins", timeout: timeout)
        let page: PluginPageWire = try connectorDecode("the plugin list", data)
        var plugins: [Plugin] = []
        for wire in page.data { plugins.append(try wire.model(self)) }
        return plugins
    }

    /// The installed plugin `name`.
    ///
    /// Throws ``MarfaError/invalid(message:)`` before a request is sent for a name that is not a plugin's, and
    /// ``ConnectorRefusal/pluginNotFound`` for a plugin that is not installed.
    public func plugin(named name: String, timeout: Duration = Server.defaultTimeout) async throws(MarfaError)
        -> Plugin
    {
        let path = try Server.pluginPath(name)
        let data = try await send("GET", path, timeout: timeout)
        let wire: PluginWire = try connectorDecode("a plugin", data)
        return try wire.model(self)
    }

    /// Removes the install record of the plugin `name`, and answers what went and what stayed.
    ///
    /// The plugin's types and edge types stay with their items. A connector loses its key and registrations.
    /// Needs `schema.write`, and `connectors.manage` as well for a plugin with a connector; the server refuses a
    /// sign-in without them with ``MarfaError/forbidden(code:message:server:)``. Throws
    /// ``ConnectorRefusal/pluginNotFound`` for a plugin that is not installed.
    @discardableResult
    public func removePlugin(
        named name: String, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> PluginRemoval {
        let path = try Server.pluginPath(name)
        let data = try await connectorWrite("DELETE", path, instanceID: instanceID, timeout: timeout)
        let wire: PluginRemovedWire = try connectorDecode("the removal of a plugin", data)
        return try wire.model(self)
    }

    func version(_ text: String) throws(MarfaError) -> PluginVersion {
        guard let version = PluginVersion(text) else {
            throw .decoding(message: "\(origin) answered a plugin with a version this build cannot read")
        }
        return version
    }
}

private struct PluginPageWire: Decodable {
    let data: [PluginWire]
}

private struct PluginWire: Decodable {
    struct Connector: Decodable {
        struct Kind: Decodable {
            let name: String
            let type: String
            let direction: String
        }

        struct Setting: Decodable {
            let name: String
            let label: String
            let kind: String
            let secret: Bool?
            let required: Bool
            let choices: [String]?
            let `default`: JSONValue?
        }

        let source: String
        let sourceName: String
        let sourceMark: String?
        let kinds: [Kind]
        let settings: [Setting]?
        let edgeTypes: [String]?

        enum CodingKeys: String, CodingKey {
            case source, kinds, settings
            case sourceName = "source_name"
            case sourceMark = "source_mark"
            case edgeTypes = "edge_types"
        }
    }

    struct Writer: Decodable {
        let kind: String
        let id: String
        let name: String
    }

    let name: String
    let title: String
    let description: String
    let mark: String
    let maker: String
    let marfa: String
    let version: String
    let types: [String]
    let edgeTypes: [String]
    let connector: Connector?
    let connectorHost: String?
    let fingerprint: String
    let installedAt: Date
    let installedBy: Writer?
    let updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case name, title, description, mark, maker, marfa, version, types, connector, fingerprint
        case edgeTypes = "edge_types"
        case connectorHost = "connector_host"
        case installedAt = "installed_at"
        case installedBy = "installed_by"
        case updatedAt = "updated_at"
    }

    func model(_ server: Server) throws(MarfaError) -> Plugin {
        Plugin(
            name: name, title: title, description: description, mark: mark, maker: maker,
            marfa: try server.version(marfa), version: try server.version(version), types: types,
            edgeTypes: edgeTypes,
            connector: connector.map { connector in
                .init(
                    source: connector.source, sourceName: connector.sourceName, sourceMark: connector.sourceMark,
                    kinds: connector.kinds.map { .init(name: $0.name, type: $0.type, direction: $0.direction) },
                    settings: (connector.settings ?? []).map {
                        .init(
                            name: $0.name, label: $0.label, kind: $0.kind, isSecret: $0.secret ?? false,
                            isRequired: $0.required, choices: $0.choices ?? [], defaultValue: $0.default)
                    }, edgeTypes: connector.edgeTypes ?? [])
            }, connectorHost: connectorHost, fingerprint: fingerprint, installedAt: installedAt,
            installedBy: installedBy.map { .init(kind: .init(rawValue: $0.kind), id: $0.id, name: $0.name) },
            updatedAt: updatedAt)
    }
}

private struct PluginRemovedWire: Decodable {
    struct Removed: Decodable {
        struct Connector: Decodable {
            let source: String
            let keyId: String?
            let registrations: [String]

            enum CodingKeys: String, CodingKey {
                case source, registrations
                case keyId = "key_id"
            }
        }

        let name: String
        let version: String
        let connector: Connector?
    }

    struct Kept: Decodable {
        struct Connector: Decodable {
            let source: String
            let state: Bool
            let agreements: Int
            let purgedLinks: Int?

            enum CodingKeys: String, CodingKey {
                case source, state, agreements
                case purgedLinks = "purged_links"
            }
        }

        let types: [String]
        let edgeTypes: [String]
        let connector: Connector?

        enum CodingKeys: String, CodingKey {
            case types, connector
            case edgeTypes = "edge_types"
        }
    }

    let removed: Removed
    let kept: Kept

    func model(_ server: Server) throws(MarfaError) -> PluginRemoval {
        PluginRemoval(
            name: removed.name, version: try server.version(removed.version),
            removedConnector: removed.connector.map {
                .init(source: $0.source, keyID: $0.keyId, registrations: $0.registrations)
            }, keptTypes: kept.types, keptEdgeTypes: kept.edgeTypes,
            keptConnector: kept.connector.map {
                .init(
                    source: $0.source, hasState: $0.state, agreements: $0.agreements,
                    purgedLinks: $0.purgedLinks ?? 0)
            })
    }
}
