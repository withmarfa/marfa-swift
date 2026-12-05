import Foundation
import Marfa

/// The settings of a plugin's connector, in the order the connector declares them.
public struct ConnectorSettings: Sendable, Hashable {
    public let plugin: String
    public let settings: [ConnectorSetting]
    /// The name of each required setting with no value the server can read and no default.
    ///
    /// The connector does not run until each is set.
    public let missing: [String]
}

/// One setting of a plugin's connector.
public struct ConnectorSetting: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        case text
        case number
        case boolean
        /// One of the choices it holds.
        case choice([String])
        /// A kind this build does not know, as the server names it.
        case other(String)
    }

    /// What a setting holds.
    public enum State: Sendable, Hashable {
        /// A setting that is not secret: the value set, or `defaultValue` while `isSet` is `false`.
        case plain(value: JSONValue?, defaultValue: JSONValue?, isSet: Bool)
        /// A secret, whose value the server never shows.
        case secret(SecretState)
    }

    public enum SecretState: Sendable, Hashable {
        case set
        case unset
        /// The secret holds a value the server can't read, because the instance was restored or moved, or its settings
        /// key was lost. Set it again.
        case unreadable
    }

    public var id: String { name }
    public let name: String
    public let label: String
    public let kind: Kind
    public let isRequired: Bool
    public let isSecret: Bool
    public let state: State
}

/// A change to one setting of a plugin's connector.
///
/// A ``secret(_:)`` value shows as `<secret>` in descriptions and reflection.
public struct ConnectorSettingChange: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    private enum Value: Sendable, Hashable {
        case text(String)
        case secret(String)
        case integer(Int64)
        case number(Double)
        case boolean(Bool)
        case remove
    }

    private let value: Value

    private init(_ value: Value) { self.value = value }

    public static func text(_ text: String) -> Self { Self(.text(text)) }
    /// Text for a setting whose ``ConnectorSetting/isSecret`` is `true`.
    ///
    /// A ``text(_:)`` change sent to a secret setting is shown like any other text.
    public static func secret(_ secret: String) -> Self { Self(.secret(secret)) }
    public static func number(_ number: Int) -> Self { Self(.integer(Int64(number))) }
    /// A number that may hold a fraction.
    ///
    /// A change holding one that is not finite throws ``MarfaError/invalid(message:)`` before a request is sent.
    public static func number(_ number: Double) -> Self { Self(.number(number)) }
    public static func boolean(_ value: Bool) -> Self { Self(.boolean(value)) }
    /// Removes the value set, so the setting takes its default again.
    public static let remove = Self(.remove)

    public var description: String {
        switch value {
        case .text(let text): "text(\(String(reflecting: text)))"
        case .secret: "secret(<secret>)"
        case .integer(let number): "number(\(number))"
        case .number(let number): "number(\(number))"
        case .boolean(let value): "boolean(\(value))"
        case .remove: "remove"
        }
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: ["change": description], displayStyle: .enum) }

    var secretValue: String? {
        guard case .secret(let secret) = value else { return nil }
        return secret
    }

    func json() throws(MarfaError) -> JSONValue {
        switch value {
        case .text(let text), .secret(let text): return .string(text)
        case .integer(let number): return .integer(number)
        case .number(let number):
            guard number.isFinite else { throw .invalid(message: "a setting's number is finite") }
            return .number(number)
        case .boolean(let value): return .bool(value)
        case .remove: return .null
        }
    }
}

extension Server {
    /// The settings of the plugin's connector, with no secret's value.
    ///
    /// Throws ``ConnectorRefusal/pluginNotFound``, and ``ConnectorRefusal/connectorNotFound`` for a plugin with no
    /// connector. Needs `connectors.manage`.
    public func connectorSettings(ofPlugin name: String, timeout: Duration = Server.defaultTimeout)
        async throws(MarfaError) -> ConnectorSettings
    {
        let data = try await send("GET", try Server.pluginPath(name, "/connector/settings"), timeout: timeout)
        return try connectorParse("the connector's settings", data, ConnectorSettings.init)
    }

    /// Changes the named settings of the plugin's connector, and answers its settings after.
    ///
    /// The server stores every change or none. It refuses with ``MarfaError/validation(code:message:details:server:)``
    /// a setting the connector does not declare, a value that does not fit its kind, and a secret with white space at
    /// either end. A value sent with ``ConnectorSettingChange/secret(_:)`` is cut from the error thrown. Needs
    /// `connectors.manage`.
    @discardableResult
    public func changeConnectorSettings(
        _ changes: [String: ConnectorSettingChange], ofPlugin name: String, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorSettings {
        let path = try Server.pluginPath(name, "/connector/settings")
        var members: [(String, JSONValue)] = []
        for (key, change) in changes.sorted(by: { $0.key < $1.key }) {
            members.append((key, try change.json()))
        }
        let secrets = changes.values.compactMap(\.secretValue).filter { !$0.isEmpty }
        let data: Data
        do {
            data = try await connectorWrite(
                "PATCH", path, body: .object(JSONObject(members)), instanceID: instanceID, timeout: timeout)
        } catch {
            throw error.removing(secrets)
        }
        return try connectorParse("the connector's settings", data, ConnectorSettings.init)
    }
}

extension ConnectorSettings {
    init(_ object: JSONObject) throws {
        plugin = try object.text("plugin")
        settings = try object.entries("settings").map(ConnectorSetting.init)
        missing = try object.texts("missing")
    }
}

extension ConnectorSetting {
    // A secret's `value` and `default` are dropped unread, whatever the answer holds.
    init(_ object: JSONObject) throws {
        name = try object.text("name")
        label = try object.text("label")
        isRequired = try object.flag("required")
        isSecret = try object.flag("secret")
        switch try object.text("kind") {
        case "text": kind = .text
        case "number": kind = .number
        case "boolean": kind = .boolean
        case "choice": kind = .choice(object["choices"]?.array?.compactMap(\.string) ?? [])
        case let other: kind = .other(other)
        }
        let isSet = try object.flag("set")
        if isSecret {
            state = .secret(object["unreadable"]?.bool == true ? .unreadable : isSet ? .set : .unset)
        } else {
            state = .plain(value: object.present("value"), defaultValue: object.present("default"), isSet: isSet)
        }
    }
}

extension JSONObject {
    fileprivate func flag(_ key: String) throws -> Bool {
        guard let value = self[key]?.bool else { throw ConnectorReadFault() }
        return value
    }

    fileprivate func texts(_ key: String) throws -> [String] {
        guard let values = self[key]?.array else { throw ConnectorReadFault() }
        return try values.map {
            guard let text = $0.string else { throw ConnectorReadFault() }
            return text
        }
    }

    fileprivate func present(_ key: String) -> JSONValue? {
        switch self[key] {
        case nil, .null?: nil
        case let value?: value
        }
    }
}

extension MarfaError {
    // A server that echoes a value back puts it in the message, the details or a redirect's address, so each text the
    // error carries has every secret cut out. An error of a case not listed here never carries the server's text.
    fileprivate func removing(_ secrets: [String]) -> MarfaError {
        guard !secrets.isEmpty else { return self }
        let cut = { (text: String) in secrets.reduce(text) { $0.replacingOccurrences(of: $1, with: "<secret>") } }
        let cutAnswer = { (answer: ServerAnswer?) in
            answer.map {
                ServerAnswer(
                    status: $0.status, code: $0.code.map(cut), details: $0.details.map { $0.cut(cut) },
                    requestId: $0.requestId.map(cut))
            }
        }
        return switch self {
        case .notFound(let code, let message, let server):
            .notFound(code: cut(code), message: cut(message), server: cutAnswer(server))
        case .unauthorized(let code, let message, let server):
            .unauthorized(code: cut(code), message: cut(message), server: cutAnswer(server))
        case .forbidden(let code, let message, let server):
            .forbidden(code: cut(code), message: cut(message), server: cutAnswer(server))
        case .validation(let code, let message, let details, let server):
            .validation(
                code: cut(code), message: cut(message), details: details.map { $0.cut(cut) },
                server: cutAnswer(server))
        case .unknownType(let message, let server):
            .unknownType(message: cut(message), server: cutAnswer(server))
        case .rateLimited(let code, let message, let retryAfter, let server):
            .rateLimited(
                code: cut(code), message: cut(message), retryAfterSeconds: retryAfter, server: cutAnswer(server))
        case .server(let status, let code, let message, let details, let server):
            .server(
                status: status, code: cut(code), message: cut(message), details: details.map { $0.cut(cut) },
                server: cutAnswer(server))
        case .unnamed(let status, let message, let server):
            .unnamed(status: status, message: cut(message), server: cutAnswer(server))
        case .redirected(let origin, let status, let location, let message, let server):
            .redirected(
                origin: origin, status: status, location: location.map(cut), message: cut(message),
                server: cutAnswer(server))
        case .contractMismatch(let served, let expected, let status, let writeSent, let message, let server):
            .contractMismatch(
                served: served.map(cut), expected: expected, status: status, writeSent: writeSent,
                message: cut(message), server: cutAnswer(server))
        case .confirmationRequired(let maxAge, let message, let server):
            .confirmationRequired(maxAgeSeconds: maxAge, message: cut(message), server: cutAnswer(server))
        case .appSignInRequired(let message, let server):
            .appSignInRequired(message: cut(message), server: cutAnswer(server))
        case .versionConflict(let message, let server):
            .versionConflict(message: cut(message), server: cutAnswer(server))
        case .instanceChanged(let message, let server):
            .instanceChanged(message: cut(message), server: cutAnswer(server))
        case .network(let message): .network(message: cut(message))
        case .decoding(let message): .decoding(message: cut(message))
        case .canceled(let message): .canceled(message: cut(message))
        case .signedOut(let origin, let message): .signedOut(origin: origin, message: cut(message))
        default: self
        }
    }
}

extension JSONValue {
    fileprivate func cut(_ text: (String) -> String) -> JSONValue {
        switch self {
        case .string(let value): .string(text(value))
        case .array(let values): .array(values.map { $0.cut(text) })
        case .object(let object):
            .object(JSONObject(object.members.map { (text($0.key), $0.value.cut(text)) }))
        default: self
        }
    }
}
