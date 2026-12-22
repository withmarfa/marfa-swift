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
    /// Whether the value spans several lines, such as a private key, so an app draws a multi-line field.
    public let isMultiline: Bool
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
    /// either end. Needs `connectors.manage`.
    ///
    /// When `changes` holds a ``ConnectorSettingChange/secret(_:)``, the error thrown keeps no words of the answer: its
    /// message is a fixed sentence, and it keeps the case, the status, a `code` and request ID only in the shape of one,
    /// and for a validation refusal the `path` of each `server.details.errors` entry that points at a key of `changes`.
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
        let secrets = changes.values.compactMap(\.secretValue)
        let data: Data
        do {
            data = try await connectorWrite(
                "PATCH", path, body: .object(JSONObject(members)), instanceID: instanceID, timeout: timeout)
        } catch {
            throw secrets.isEmpty
                ? error : error.withoutServerText(keepingPaths: Set(changes.keys), secrets: secrets)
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
        isMultiline = object["multiline"]?.bool == true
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
    func flag(_ key: String) throws -> Bool {
        guard let value = self[key]?.bool else { throw ConnectorReadFault() }
        return value
    }

    func texts(_ key: String) throws -> [String] {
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
    // A server can echo a secret in any form (cut short, escaped, encoded, inside another secret), so no search for it
    // is trusted: everything the server or a redirect wrote goes, but for words that have the shape of a code or an ID
    // and the setting names the caller sent. A word equal to a sent secret, or holding one of four characters or more,
    // goes too, since a secret can be code-shaped; a shorter secret inside a word tells nothing of it.
    fileprivate func withoutServerText(keepingPaths names: Set<String>, secrets: [String]) -> MarfaError {
        let said = "\(fixedText.sentence); the answer's words are left out because the change held a secret"
        let clean = { (word: String) in
            !secrets.contains { $0 == word || ($0.count >= 4 && word.contains($0)) }
        }
        let isCode = { (word: String) in FixedErrorText.isCode(word) && clean(word) }
        let code = { (word: String) in isCode(word) ? word : "unknown" }
        let kept = { (answer: ServerAnswer?, details: JSONValue?) in
            answer.map {
                ServerAnswer(
                    status: $0.status, code: $0.code.flatMap { isCode($0) ? $0 : nil }, details: details,
                    requestId: $0.requestId.flatMap { Self.isRequestID($0) && clean($0) ? $0 : nil })
            }
        }
        let paths = { (details: JSONValue?) -> JSONValue? in
            guard let errors = details?.object?["errors"]?.array else { return nil }
            let pointers = Set(
                names.map {
                    "/" + $0.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
                })
            let named = errors.compactMap { $0.object?["path"]?.string }.filter(pointers.contains)
            return .object(JSONObject([("errors", .array(named.map { .object(JSONObject([("path", .string($0))])) }))]))
        }
        return switch self {
        case .notFound(let refused, _, let answer):
            .notFound(code: code(refused), message: said, server: kept(answer, nil))
        case .unauthorized(let refused, _, let answer):
            .unauthorized(code: code(refused), message: said, server: kept(answer, nil))
        case .forbidden(let refused, _, let answer):
            .forbidden(code: code(refused), message: said, server: kept(answer, nil))
        case .validation(let refused, _, let details, let answer):
            .validation(
                code: code(refused), message: said, details: paths(details),
                server: kept(answer, paths(answer?.details)))
        case .unknownType(_, let answer): .unknownType(message: said, server: kept(answer, nil))
        case .rateLimited(let refused, _, let retryAfter, let answer):
            .rateLimited(code: code(refused), message: said, retryAfterSeconds: retryAfter, server: kept(answer, nil))
        case .server(let status, let refused, _, _, let answer):
            .server(status: status, code: code(refused), message: said, details: nil, server: kept(answer, nil))
        case .unnamed(let status, _, let answer): .unnamed(status: status, message: said, server: kept(answer, nil))
        case .redirected(let origin, let status, _, _, let answer):
            .redirected(origin: origin, status: status, location: nil, message: said, server: kept(answer, nil))
        case .contractMismatch(let served, let expected, let status, let writeSent, _, let answer):
            .contractMismatch(
                served: served.flatMap { Int($0) != nil && $0.allSatisfy(\.isASCII) && clean($0) ? $0 : nil },
                expected: expected, status: status, writeSent: writeSent, message: said, server: kept(answer, nil))
        case .copyExpired(let reason, _, let answer):
            .copyExpired(reason: code(reason), message: said, server: kept(answer, nil))
        case .streamIncomplete(let reason, _, let answer):
            .streamIncomplete(reason: code(reason), message: said, server: kept(answer, nil))
        case .trashPlanChanged(_, let answer): .trashPlanChanged(message: said, server: kept(answer, nil))
        case .versionConflict(_, let answer): .versionConflict(message: said, server: kept(answer, nil))
        case .instanceChanged(_, let answer): .instanceChanged(message: said, server: kept(answer, nil))
        case .confirmationRequired(let maxAge, _, let answer):
            .confirmationRequired(maxAgeSeconds: maxAge, message: said, server: kept(answer, nil))
        case .appSignInRequired(_, let answer): .appSignInRequired(message: said, server: kept(answer, nil))
        case .serverTooOld: .serverTooOld(served: "", oldest: "", message: said)
        case .io: .io(message: said)
        case .network: .network(message: said)
        case .noConnection: .noConnection(message: said)
        case .decoding: .decoding(message: said)
        case .canceled: .canceled(message: said)
        case .invalid: .invalid(message: said)
        case .signedOut(let origin, _): .signedOut(origin: origin, message: said)
        case .noKeychain: .noKeychain(message: said)
        case .renewalRefused(let reason, _): .renewalRefused(reason: reason, message: said)
        case .fault: .fault(message: said)
        case .keyChanging: .keyChanging(message: said)
        case .closed: .closed(message: said)
        case .noServer: .noServer(message: said)
        case .store, .storeBusy, .storeDamaged, .storageFull, .noCursor, .hydrationIncomplete, .noCatalog, .wrongSchema,
            .readingHandle, .unsentDiffers, .wrongServer, .bytesAbsent, .noRoom, .itemBeingRemoved, .firstSyncWaiting,
            .syncPaused, .notAnswerable:
            self
        }
    }

    // The shape Marfa's server gives a request ID.
    private static func isRequestID(_ text: String) -> Bool {
        (1...128).contains(text.utf8.count)
            && text.utf8.allSatisfy {
                $0 == 0x2D || $0 == 0x5F || (0x30...0x39).contains($0) || (0x41...0x5A).contains($0)
                    || (0x61...0x7A).contains($0)
            }
    }
}
