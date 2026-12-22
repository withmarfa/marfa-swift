import Foundation
import Marfa

/// Whether a connector host sandboxes the connectors it runs, as the host last reported.
public struct ConnectorHostSandbox: Sendable, Hashable {
    public enum Mode: Sendable, Hashable {
        case on
        case off
        /// A mode this build does not know, as the server names it.
        case other(String)

        init(_ text: String) {
            switch text {
            case "on": self = .on
            case "off": self = .off
            default: self = .other(text)
            }
        }
    }

    public let mode: Mode
    public let warning: String?
}

/// A plugin's connector: its controls, and the sandbox its host last reported.
public struct ConnectorControl: Sendable, Hashable {
    public let plugin: String
    public let source: String
    /// The ID of the host the connector is assigned to, or `nil`.
    public let host: String?
    /// The ID of the registration the connector's current key made, or `nil`.
    public let registration: String?
    public let isPaused: Bool
    /// When the owner last asked for a run now, until the connector reports that run; `nil` where none waits.
    public let runRequestedAt: Date?
    /// The mapping's version, `0` until one is saved.
    public let mappingVersion: Int
    public let pendingRewrites: Int
    public let pendingPreviews: Int
    /// The minutes the host waits between runs: the owner's choice where there is one, else the plugin's.
    public let runEveryMinutes: Int
    public let runEveryMinutesDefault: Int
    /// The owner's choice of minutes, or `nil` where they chose none.
    public let runEveryMinutesSet: Int?
    /// The sandbox status the assigned host reported for the current key, or `nil` where there is no report.
    public let hostSandbox: ConnectorHostSandbox?
}

/// A plugin's connector and the host it is assigned to.
public struct ConnectorAssignment: Sendable, Hashable {
    public let plugin: String
    public let source: String
    public let host: String?
    /// Whether that host minted a key for the connector that still stands.
    public let keyMinted: Bool
}

/// A connector host: one machine that runs connectors.
public struct ConnectorHost: Sendable, Hashable, Identifiable {
    public struct AssignedConnector: Sendable, Hashable {
        public let plugin: String
        public let version: String
        public let keyMinted: Bool
    }

    public let id: String
    public let name: String
    public let createdAt: Date
    public let updatedAt: Date
    public let lastSeenAt: Date?
    /// Whether the host holds a live key.
    public let isLinked: Bool
    /// When the host's unredeemed link ends, or `nil` where none stands.
    public let linkExpiresAt: Date?
    public let connectors: [AssignedConnector]
}

/// A connector host and a one-time link that gives it its own key.
///
/// The server shows `code` and `link` once, and they work once, until `expiresAt`. Printing, dumping or reflecting the
/// value shows neither.
public struct ConnectorHostLink: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public let host: ConnectorHost
    public let link: String
    public let code: String
    public let expiresAt: Date

    public var description: String { "ConnectorHostLink(host: \(host.id), expiresAt: \(expiresAt))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["host": host.id, "expiresAt": expiresAt]) }
}

/// What deleting a connector host removed.
public struct ConnectorHostRemoval: Sendable, Hashable {
    public let id: String
    public let name: String
    /// How many keys the server revoked: the host's own and each connector key it minted.
    public let revokedKeys: Int
    /// The plugins whose connectors were assigned to the host and now are to none.
    public let unassigned: [String]
}

extension Server {
    /// The connector of the plugin `name`: its controls, and the sandbox status its host last reported.
    ///
    /// Throws ``ConnectorRefusal/pluginNotFound`` and ``ConnectorRefusal/pluginConnectorNotFound``. Needs
    /// `connectors.manage`.
    public func connectorControl(ofPlugin name: String, timeout: Duration = Server.defaultTimeout)
        async throws(MarfaError) -> ConnectorControl
    {
        let data = try await send("GET", try Server.pluginPath(name, "/connector"), timeout: timeout)
        return try control(data, "a connector")
    }

    /// Pauses the plugin's connector, and drops a run asked for.
    ///
    /// The connector stops itself, and the server still takes its writes. Needs `connectors.manage`.
    public func pauseConnector(
        ofPlugin name: String, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorControl {
        try await controlWrite("POST", name, "/connector/pause", nil, instanceID, timeout)
    }

    /// Resumes the plugin's connector.
    ///
    /// Needs `connectors.manage`.
    public func resumeConnector(
        ofPlugin name: String, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorControl {
        try await controlWrite("POST", name, "/connector/resume", nil, instanceID, timeout)
    }

    /// Asks the plugin's connector to run now.
    ///
    /// Throws ``ConnectorRefusal/paused`` while the connector is paused. Needs `connectors.manage`.
    public func runConnectorNow(
        ofPlugin name: String, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorControl {
        try await controlWrite("POST", name, "/connector/run", nil, instanceID, timeout)
    }

    /// Sets how often the plugin's connector runs, in place of the interval the plugin declares.
    ///
    /// Throws ``MarfaError/invalid(message:)`` before a request is sent for `minutes` outside 5 to 1440. Needs
    /// `connectors.manage`.
    public func setConnectorInterval(
        _ minutes: Int, ofPlugin name: String, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorControl {
        guard (5...1440).contains(minutes) else {
            throw .invalid(message: "a connector's interval is 5 to 1440 minutes")
        }
        return try await controlWrite(
            "PUT", name, "/connector/interval", ["every_minutes": .integer(Int64(minutes))], instanceID, timeout)
    }

    /// Removes the owner's choice of interval, so the interval the plugin declares applies.
    ///
    /// Needs `connectors.manage`.
    public func clearConnectorInterval(
        ofPlugin name: String, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorControl {
        try await controlWrite("DELETE", name, "/connector/interval", nil, instanceID, timeout)
    }

    /// Assigns the plugin's connector to the host `host`, or to none with `nil`.
    ///
    /// Moving it revokes the key its former host minted for it. Throws ``ConnectorRefusal/connectorNotFound`` for a
    /// plugin with no connector, and ``ConnectorRefusal/connectorHostNotFound``. Needs `connectors.manage`.
    @discardableResult
    public func assignConnector(
        ofPlugin name: String, toHost host: String?, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorAssignment {
        let path = try Server.pluginPath(name, "/connector")
        if let host, host.isEmpty { throw .invalid(message: "a host's ID is not empty") }
        let data = try await connectorWrite(
            "PUT", path, body: ["host": host.map(JSONValue.string) ?? .null], instanceID: instanceID,
            timeout: timeout)
        let wire: AssignmentWire = try connectorDecode("the assignment of a connector", data)
        return ConnectorAssignment(plugin: wire.plugin, source: wire.source, host: wire.host, keyMinted: wire.keyMinted)
    }

    /// Every connector host, oldest first, with the connectors assigned to each.
    ///
    /// Needs `connectors.manage`.
    public func connectorHosts(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> [ConnectorHost] {
        let data = try await send("GET", "/connector-hosts", timeout: timeout)
        let page: HostPageWire = try connectorDecode("the connector hosts", data)
        return page.data.map(\.model)
    }

    /// The connector host `id`.
    ///
    /// Needs `connectors.manage`; throws ``ConnectorRefusal/connectorHostNotFound``.
    public func connectorHost(id: String, timeout: Duration = Server.defaultTimeout) async throws(MarfaError)
        -> ConnectorHost
    {
        let data = try await send(
            "GET", "/connector-hosts/\(try Server.connectorID(id, "a host's ID"))", timeout: timeout)
        let wire: HostWire = try connectorDecode("a connector host", data)
        return wire.model
    }

    /// Makes a connector host, and answers it with a one-time link that gives the host program its own key.
    ///
    /// The link works once, within 15 minutes, and the server does not show its code again. Throws
    /// ``MarfaError/invalid(message:)`` before a request is sent for a `name` empty once trimmed or over 100
    /// characters.
    ///
    /// Needs `connectors.manage` and a sign-in from the last fifteen minutes. A server not set up with `confirming`
    /// throws ``MarfaError/confirmationRequired(maxAgeSeconds:message:server:)``: confirm the sign-in and call again.
    /// One made from a key throws ``MarfaError/appSignInRequired(message:server:)``.
    public func createConnectorHost(
        named name: String, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorHostLink {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.unicodeScalars.count <= 100 else {
            throw .invalid(message: "a host's name is 1 to 100 characters")
        }
        let data = try await connectorWrite(
            "POST", "/connector-hosts", body: ["name": .string(name)], instanceID: instanceID, timeout: timeout)
        return try hostLink(data)
    }

    /// Makes a fresh one-time link for the host, to move it to a new machine.
    ///
    /// It replaces any link the host has not redeemed, and redeeming it revokes the host's key. Needs
    /// `connectors.manage` and a sign-in from the last fifteen minutes, with the same refusals as
    /// ``createConnectorHost(named:expecting:timeout:)``; throws ``ConnectorRefusal/connectorHostNotFound``.
    public func createConnectorHostLink(
        id: String, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorHostLink {
        let path = "/connector-hosts/\(try Server.connectorID(id, "a host's ID"))/link"
        return try hostLink(try await connectorWrite("POST", path, instanceID: instanceID, timeout: timeout))
    }

    /// Deletes the connector host and its link, revokes its key and every connector key it minted, and assigns its
    /// connectors to no host.
    ///
    /// Needs `connectors.manage`; throws ``ConnectorRefusal/connectorHostNotFound``.
    @discardableResult
    public func deleteConnectorHost(
        id: String, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorHostRemoval {
        let path = "/connector-hosts/\(try Server.connectorID(id, "a host's ID"))"
        let data = try await connectorWrite("DELETE", path, instanceID: instanceID, timeout: timeout)
        let wire: HostRemovedWire = try connectorDecode("the removal of a connector host", data)
        return ConnectorHostRemoval(
            id: wire.removed.id, name: wire.removed.name, revokedKeys: wire.revokedKeys, unassigned: wire.unassigned)
    }

    private func controlWrite(
        _ method: String, _ name: String, _ tail: String, _ body: JSONValue?, _ instanceID: String?,
        _ timeout: Duration
    ) async throws(MarfaError) -> ConnectorControl {
        let path = try Server.pluginPath(name, tail)
        let data = try await connectorWrite(method, path, body: body, instanceID: instanceID, timeout: timeout)
        return try control(data, "a connector")
    }

    private func control(_ data: Data, _ call: String) throws(MarfaError) -> ConnectorControl {
        let wire: ControlWire = try connectorDecode(call, data)
        return ConnectorControl(
            plugin: wire.plugin, source: wire.source, host: wire.host, registration: wire.registration,
            isPaused: wire.paused, runRequestedAt: wire.runRequestedAt, mappingVersion: wire.mappingVersion,
            pendingRewrites: wire.rewrites, pendingPreviews: wire.previews, runEveryMinutes: wire.runEveryMinutes,
            runEveryMinutesDefault: wire.runEveryMinutesDefault, runEveryMinutesSet: wire.runEveryMinutesSet,
            hostSandbox: wire.hostSandbox.map { .init(mode: .init($0.mode), warning: $0.warning) })
    }

    private func hostLink(_ data: Data) throws(MarfaError) -> ConnectorHostLink {
        let wire: HostLinkWire = try connectorDecode("a connector host link", data)
        return ConnectorHostLink(host: wire.host.model, link: wire.link, code: wire.code, expiresAt: wire.expiresAt)
    }
}

struct SandboxWire: Decodable {
    let mode: String
    let warning: String?
}

private struct ControlWire: Decodable {
    let plugin: String
    let source: String
    let host: String?
    let registration: String?
    let paused: Bool
    let runRequestedAt: Date?
    let mappingVersion: Int
    let rewrites: Int
    let previews: Int
    let runEveryMinutes: Int
    let runEveryMinutesDefault: Int
    let runEveryMinutesSet: Int?
    let hostSandbox: SandboxWire?

    enum CodingKeys: String, CodingKey {
        case plugin, source, host, registration, paused, rewrites, previews
        case runRequestedAt = "run_requested_at"
        case mappingVersion = "mapping_version"
        case runEveryMinutes = "run_every_minutes"
        case runEveryMinutesDefault = "run_every_minutes_default"
        case runEveryMinutesSet = "run_every_minutes_set"
        case hostSandbox = "host_sandbox"
    }
}

private struct AssignmentWire: Decodable {
    let plugin: String
    let source: String
    let host: String?
    let keyMinted: Bool

    enum CodingKeys: String, CodingKey {
        case plugin, source, host
        case keyMinted = "key_minted"
    }
}

private struct HostPageWire: Decodable {
    let data: [HostWire]
}

private struct HostWire: Decodable {
    struct Connector: Decodable {
        let plugin: String
        let version: String
        let keyMinted: Bool

        enum CodingKeys: String, CodingKey {
            case plugin, version
            case keyMinted = "key_minted"
        }
    }

    let id: String
    let name: String
    let createdAt: Date
    let updatedAt: Date
    let lastSeenAt: Date?
    let linked: Bool
    let linkExpiresAt: Date?
    let connectors: [Connector]

    enum CodingKeys: String, CodingKey {
        case id, name, linked, connectors
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case lastSeenAt = "last_seen_at"
        case linkExpiresAt = "link_expires_at"
    }

    var model: ConnectorHost {
        ConnectorHost(
            id: id, name: name, createdAt: createdAt, updatedAt: updatedAt, lastSeenAt: lastSeenAt, isLinked: linked,
            linkExpiresAt: linkExpiresAt,
            connectors: connectors.map { .init(plugin: $0.plugin, version: $0.version, keyMinted: $0.keyMinted) })
    }
}

private struct HostLinkWire: Decodable {
    let host: HostWire
    let link: String
    let code: String
    let expiresAt: Date

    enum CodingKeys: String, CodingKey {
        case host, link, code
        case expiresAt = "expires_at"
    }
}

private struct HostRemovedWire: Decodable {
    struct Removed: Decodable {
        let id: String
        let name: String
    }

    let removed: Removed
    let revokedKeys: Int
    let unassigned: [String]

    enum CodingKeys: String, CodingKey {
        case removed, unassigned
        case revokedKeys = "revoked_keys"
    }
}
