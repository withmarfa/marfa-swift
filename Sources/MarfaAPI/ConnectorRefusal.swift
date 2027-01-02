import Foundation
import Marfa

/// Why the server refused a call about plugins, connectors, hosts, mappings, previews or sources, for the refusals an
/// app tells apart.
///
/// A refusal every call can meet stays a ``MarfaError`` case: ``MarfaError/validation(code:message:details:server:)``,
/// ``MarfaError/forbidden(code:message:server:)`` (a sign-in without `connectors.manage` names it in
/// `server.details.required_scope`), ``MarfaError/instanceChanged(message:server:)`` and
/// ``MarfaError/rateLimited(code:message:retryAfterSeconds:server:)``.
public enum ConnectorRefusal: Sendable, Hashable {
    /// No plugin of that name is installed (404 `plugin_not_found`).
    case pluginNotFound
    /// The plugin is installed and its bundle has no connector (404 `plugin_connector_not_found`).
    case pluginConnectorNotFound
    /// No connector registration has that ID, or the plugin has no connector to assign (404 `connector_not_found`).
    case connectorNotFound
    /// No connector host has that ID (404 `connector_host_not_found`).
    case connectorHostNotFound
    /// A mapping save named a version that is no longer current, and stored nothing (409 `connector_mapping_stale`).
    ///
    /// `currentVersion` is the version to read the mapping again at; `nil` where the server named none.
    case mappingStale(currentVersion: Int?)
    /// The connector is paused, so it takes no run now (409 `connector_paused`).
    case paused
    /// The plugin holds `limit` previews that have not expired, all waiting (409 `connector_previews_full`).
    case previewsFull(limit: Int?)
    /// The plugin holds no preview with that ID, or it expired (404 `connector_preview_not_found`).
    case previewNotFound
    /// The plugin's connector declares no sign-in (409 `connector_sign_in_not_declared`), for `plugin` where the server
    /// names it.
    case signInNotDeclared(plugin: String?)
    /// A setting the sign-in needs holds no value the server can read (409 `connector_sign_in_settings_missing`).
    ///
    /// `settings` names each such setting.
    case signInSettingsMissing(settings: [String])
    /// The source keeps nothing to delete, or `source(_:)` finds none (404 `source_not_found`).
    case sourceNotFound
    /// A connector is registered for the source, so nothing was deleted (409 `connector_source_held`); `connectorID` is
    /// its registration.
    case sourceRegistered(connectorID: String)
}

extension MarfaError {
    /// What a call about a connector was refused for, or `nil` for every other error.
    public var connectorRefusal: ConnectorRefusal? {
        switch self {
        case .notFound("plugin_not_found", _, _): .pluginNotFound
        case .notFound("plugin_connector_not_found", _, _): .pluginConnectorNotFound
        case .notFound("connector_not_found", _, _): .connectorNotFound
        case .notFound("connector_host_not_found", _, _): .connectorHostNotFound
        case .notFound("connector_preview_not_found", _, _): .previewNotFound
        case .notFound("source_not_found", _, _): .sourceNotFound
        case .server(409, "connector_source_held", _, let details, _):
            details?.object?["connector_id"]?.string.map { .sourceRegistered(connectorID: $0) }
        case .server(409, "connector_mapping_stale", _, let details, _):
            .mappingStale(currentVersion: details?.object?["version"]?.integer.flatMap { Int(exactly: $0) })
        case .server(409, "connector_paused", _, _, _): .paused
        case .server(409, "connector_previews_full", _, let details, _):
            .previewsFull(limit: details?.object?["limit"]?.integer.flatMap { Int(exactly: $0) })
        case .server(409, "connector_sign_in_not_declared", _, let details, _):
            .signInNotDeclared(plugin: details?.object?["plugin"]?.string)
        case .server(409, "connector_sign_in_settings_missing", _, let details, _):
            .signInSettingsMissing(settings: details?.object?["settings"]?.array?.compactMap(\.string) ?? [])
        default: nil
        }
    }
}
