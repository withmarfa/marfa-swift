import Foundation
import Marfa

/// A value a setting holds.
public protocol SettingValue: Sendable, Hashable {
    init?(setting: JSONValue)
    var setting: JSONValue { get }
}

extension Int: SettingValue {
    public init?(setting: JSONValue) {
        guard let value = setting.integer, let whole = Int(exactly: value) else { return nil }
        self = whole
    }

    public var setting: JSONValue { .integer(Int64(self)) }
}

extension Double: SettingValue {
    public init?(setting: JSONValue) {
        guard let value = setting.number else { return nil }
        self = value
    }

    public var setting: JSONValue { .number(self) }
}

extension Bool: SettingValue {
    public init?(setting: JSONValue) {
        guard let value = setting.bool else { return nil }
        self = value
    }

    public var setting: JSONValue { .bool(self) }
}

extension String: SettingValue {
    public init?(setting: JSONValue) {
        guard let value = setting.string else { return nil }
        self = value
    }

    public var setting: JSONValue { .string(self) }
}

extension Array: SettingValue where Element == String {
    public init?(setting: JSONValue) {
        guard let values = setting.array else { return nil }
        var texts: [String] = []
        for value in values {
            guard let text = value.string else { return nil }
            texts.append(text)
        }
        self = texts
    }

    public var setting: JSONValue { .array(map(JSONValue.string)) }
}

/// A setting of the instance, named as the server names it, with the type of its value.
///
/// The settings are the static members, such as ``versionRecentDays``. A server newer than this build can hold
/// settings with no key here: ``InstanceConfig/otherSettings`` returns them as written.
public struct ConfigKey<Value: SettingValue>: Sendable, Hashable {
    public let name: String
    /// Whether changing the setting needs the owner signed in within the last fifteen minutes.
    ///
    /// A key refuses with ``MarfaError/appSignInRequired(message:server:)``; a ``Server`` set up with
    /// ``Server/confirming(from:prefersEphemeralWebBrowserSession:)`` signs the owner in again by itself.
    public let needsRecentSignIn: Bool
    /// Whether the server never answers the setting's value, and names it in ``InstanceConfig/secretsSet`` once set.
    public let isSecret: Bool

    init(_ name: String) {
        self.name = name
        self.needsRecentSignIn = KnownSettings.needingRecentSignIn.contains(name)
        self.isSecret = KnownSettings.secrets.contains(name)
    }
}

/// What the enforcement levers hold.
public struct Enforcement: Sendable, Hashable {
    /// The types the lever applies to, and the sources it names where it names any.
    public struct Rule: Sendable, Hashable {
        public var types: [String]
        public var sources: [String]

        public init(types: [String], sources: [String]) {
            self.types = types
            self.sources = sources
        }
    }

    /// The types that only a declared writer may write; `nil` where the lever is off.
    public var strictMode: [String]?
    public var sourceAllowlist: Rule?
    public var sourceFilter: Rule?

    public init(strictMode: [String]? = nil, sourceAllowlist: Rule? = nil, sourceFilter: Rule? = nil) {
        self.strictMode = strictMode
        self.sourceAllowlist = sourceAllowlist
        self.sourceFilter = sourceFilter
    }
}

/// What moving the sign-in address did or would do.
public struct AddressConsequence: Sendable, Hashable {
    public let code: AddressConsequenceCode
    public let sentence: String
    /// How many of the thing it affects, or `nil` where the server gives none.
    public let count: Int?

    static func read(_ details: JSONValue?) -> [AddressConsequence] {
        let entries = details?.object?["consequences"]?.array ?? []
        return entries.compactMap { $0.object.flatMap { try? AddressConsequence($0) } }
    }

    init(_ object: JSONObject) throws {
        code = .init(rawValue: try object.text("code"))
        sentence = try object.text("sentence")
        count = try object.optionalCount("count")
    }
}

/// What the owner does after the sign-in address moved.
public struct AddressNextStep: Sendable, Hashable {
    public let code: AddressNextStepCode
    public let sentence: String
    public let url: URL
}

/// The instance's settings, as ``Server/config(timeout:)`` and the calls that change them answer.
///
/// A setting nobody has set is `nil`.
public struct InstanceConfig: Sendable, Hashable {
    public let instanceID: String
    public let enforcement: Enforcement
    /// Send this back with a change to ``Enforcement``; the server refuses it with
    /// ``OwnerRefusal/changedSinceRead(currentVersion:)`` once another change was made.
    public let enforcementRevision: String
    public let typesWithoutWriter: [String]
    /// The secret settings that hold a value; the values are never answered.
    public let secretsSet: [String]
    /// What a move of the sign-in address did, where this write made one.
    public let signInMoved: SignInMove?
    /// Every member of the answer, as written.
    public let members: JSONObject

    public struct SignInMove: Sendable, Hashable {
        public let consequences: [AddressConsequence]
        public let nextSteps: [AddressNextStep]
    }

    /// The value of `key`, or `nil` where it is unset, or holds a value of another kind.
    public subscript<Value: SettingValue>(key: ConfigKey<Value>) -> Value? {
        members[key.name].flatMap { Value(setting: $0) }
    }

    /// The settings this build has no key for, as the server wrote them.
    public var otherSettings: JSONObject {
        let own: Set<String> = [
            "instance_id", "enforcement", "enforcement_revision", "types_without_writer", "secrets_set",
            "sign_in_moved",
        ]
        return JSONObject(
            members: members.members.filter { !KnownSettings.names.contains($0.key) && !own.contains($0.key) })
    }
}

/// A change to the settings.
///
/// Name what to change; a setting left out stays as it is.
///
/// Printing, dumping or reflecting the value shows no secret setting's value.
public struct ConfigChange: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    private var members = JSONObject()
    /// The enforcement levers to put on, with the revision they were read at; every lever left `nil` goes off.
    public var enforcement: (levers: Enforcement, revision: String)?
    /// Whether the owner agreed to what moving the sign-in address does.
    public var confirmsSignInAddressChange = false

    public init() {}

    public static func == (lhs: ConfigChange, rhs: ConfigChange) -> Bool {
        lhs.members == rhs.members && lhs.enforcement?.levers == rhs.enforcement?.levers
            && lhs.enforcement?.revision == rhs.enforcement?.revision
            && lhs.confirmsSignInAddressChange == rhs.confirmsSignInAddressChange
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(members)
        hasher.combine(enforcement?.levers)
        hasher.combine(enforcement?.revision)
        hasher.combine(confirmsSignInAddressChange)
    }

    public mutating func set<Value: SettingValue>(_ key: ConfigKey<Value>, to value: Value) {
        write(key.name, value.setting)
    }

    /// Removes the setting, so the server's default applies.
    public mutating func clear<Value: SettingValue>(_ key: ConfigKey<Value>) {
        write(key.name, .null)
    }

    /// Whether any setting this changes needs the owner signed in within the last fifteen minutes.
    public var needsRecentSignIn: Bool {
        members.keys.contains { KnownSettings.needingRecentSignIn.contains($0) }
    }

    public var description: String {
        let shown = members.members.map { "\($0.key): \(redacted($0.key, $0.value))" }
        return "ConfigChange(\(shown.joined(separator: ", ")))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(
            self, children: members.members.map { (label: $0.key, value: redacted($0.key, $0.value)) },
            displayStyle: .struct)
    }

    private func redacted(_ name: String, _ value: JSONValue) -> String {
        guard !KnownSettings.secrets.contains(name) else { return value == .null ? "null" : "<redacted>" }
        return String(describing: value)
    }

    private mutating func write(_ name: String, _ value: JSONValue) {
        members[name] = value
    }

    func body(replacing: Bool) -> JSONObject {
        var body = JSONObject()
        for member in members.members where !(replacing && member.value == .null) {
            body[member.key] = member.value
        }
        if let enforcement {
            var levers = JSONObject()
            if let types = enforcement.levers.strictMode {
                levers["strict_mode"] = .object(["types": .array(types.map(JSONValue.string))])
            }
            for (name, rule) in [
                ("source_allowlist", enforcement.levers.sourceAllowlist),
                ("source_filter", enforcement.levers.sourceFilter),
            ] {
                if let rule {
                    levers[name] = .object([
                        "types": .array(rule.types.map(JSONValue.string)),
                        "sources": .array(rule.sources.map(JSONValue.string)),
                    ])
                }
            }
            body["enforcement"] = .object(levers)
            body["enforcement_revision"] = .string(enforcement.revision)
        }
        if confirmsSignInAddressChange { body["confirm_sign_in_address_change"] = .bool(true) }
        return body
    }
}

/// One stored setting with its rule.
public struct SettingEntry: Sendable, Hashable, Identifiable {
    public let key: String
    public let description: String
    /// What the instance runs on now.
    public let value: JSONValue
    public let defaultValue: JSONValue
    /// What is stored, `null` where nothing is.
    public let stored: JSONValue
    public let rule: String
    /// Whether the stored value no longer reads, so the instance runs on the default.
    public let isUnreadable: Bool
    /// The settings whose rules hold across this one.
    public let together: [String]
    public let isSecret: Bool
    /// For a secret, whether it holds a value.
    public let isSet: Bool?

    public var id: String { key }
}

/// Every stored setting, the rules across settings, and the settings only the environment sets.
public struct SettingsListing: Sendable, Hashable {
    public struct Rule: Sendable, Hashable {
        public let name: String
        public let description: String
        public let keys: [String]
    }

    public struct StartOnly: Sendable, Hashable {
        public let name: String
        public let description: String
        public let isSecret: Bool
        public let isSet: Bool
    }

    public let settings: [SettingEntry]
    public let rules: [Rule]
    public let startOnly: [StartOnly]
}

/// What the instance holds that the credential can reach.
public struct InstanceOverview: Sendable, Hashable {
    public struct Credential: Sendable, Hashable {
        /// What the owner calls it, for a key or an app.
        public let label: String?
        public let kind: CredentialKind
        /// The types the credential may write, read and not reach; `nil` for a list the server left out.
        public let writableTypes: [String]?
        public let readableTypes: [String]?
        public let unreachableTypes: [String]?
        public let permissions: [CredentialPermission]
    }

    public struct TypeCount: Sendable, Hashable, Identifiable {
        public let id: String
        public let description: String?
        public let parent: String?
        public let count: Int
    }

    public struct EdgeTypeCount: Sendable, Hashable, Identifiable {
        public let id: String
        public let reverseName: String?
        public let description: String?
        public let access: EdgeTypeAccess
        public let count: Int
    }

    public struct TagCount: Sendable, Hashable {
        public let tag: String
        public let count: Int
    }

    public struct Titled: Sendable, Hashable, Identifiable {
        public let id: String
        public let title: String
    }

    public let name: String
    public let version: String
    public let credential: Credential
    public let types: [TypeCount]
    /// How many items the credential reaches in all, where the server says.
    public let total: Int?
    public let edgeTypes: [EdgeTypeCount]
    public let tags: [TagCount]
    public let views: [Titled]
    public let folders: [Titled]
    /// For each list the server cut short, how many it left out.
    public let truncated: [String: Int]
}

/// An instance permission a credential holds, by the name the server gives it.
public enum CredentialPermission: Sendable, Hashable {
    case granted(InstancePermission)
    /// The permission a connector host's key holds, which no app can ask for.
    case connectorsHost
    /// A permission this build does not know, as the server names it.
    case other(String)

    public init(rawValue: String) {
        if let known = InstancePermission(rawValue: rawValue) {
            self = .granted(known)
        } else if rawValue == "connectors.host" {
            self = .connectorsHost
        } else {
            self = .other(rawValue)
        }
    }
}

extension Server {
    /// What the instance holds that the credential can reach, and what the credential may do.
    ///
    /// Needs no permission.
    public func overview(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> InstanceOverview {
        let data = try await send("GET", "/overview", timeout: timeout)
        return try connectorParse("the overview", data) { object in
            let instance = try object.object("instance")
            let credential = try object.object("credential")
            let typeMap = try credential.optionalObject("type_permissions")
            return InstanceOverview(
                name: try instance.text("name"), version: try instance.text("version"),
                credential: .init(
                    label: try credential.optionalText("label"), kind: .init(rawValue: try credential.text("kind")),
                    writableTypes: try typeMap?.optionalTexts("write"),
                    readableTypes: try typeMap?.optionalTexts("read"),
                    unreachableTypes: try typeMap?.optionalTexts("none"),
                    permissions: try credential.optionalTexts("permissions")?.map(CredentialPermission.init(rawValue:))
                        ?? []),
                types: try object.optionalEntries("types")?.map {
                    .init(
                        id: try $0.text("id"), description: try $0.optionalText("description"),
                        parent: try $0.optionalText("parent"), count: try $0.count("count"))
                } ?? [],
                total: try object.optionalCount("total"),
                edgeTypes: try object.optionalEntries("edge_types")?.map {
                    .init(
                        id: try $0.text("id"), reverseName: try $0.optionalText("reverse_name"),
                        description: try $0.optionalText("description"),
                        access: .init(rawValue: try $0.text("access")), count: try $0.count("count"))
                } ?? [],
                tags: try object.optionalEntries("tags")?.map {
                    .init(tag: try $0.text("tag"), count: try $0.count("count"))
                } ?? [],
                views: try object.optionalEntries("views")?.map {
                    .init(id: try $0.text("id"), title: try $0.text("title"))
                } ?? [],
                folders: try object.optionalEntries("folders")?.map {
                    .init(id: try $0.text("id"), title: try $0.text("title"))
                } ?? [],
                truncated: try object.optionalObject("truncated") == nil ? [:] : try object.counts("truncated"))
        }
    }

    /// The instance's settings.
    ///
    /// Needs `config.manage`.
    public func config(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> InstanceConfig {
        let data = try await send("GET", "/config", timeout: timeout)
        return try connectorParse("the settings", data, InstanceConfig.init)
    }

    /// Changes the settings `change` names and answers the settings as stored.
    ///
    /// Needs `config.manage`. A change to a setting with ``ConfigKey/needsRecentSignIn`` waits for the owner's sign-in
    /// from the last fifteen minutes.
    ///
    /// A change to `sign_in_address` is refused with
    /// ``OwnerRefusal/signInAddressChangeUnconfirmed(consequences:)`` until ``ConfigChange/confirmsSignInAddressChange``
    /// is set; ``Client/check(_:)`` and ``Client/apply(_:expecting:)`` take the owner through that in steps.
    ///
    /// Throws ``OwnerRefusal/changedSinceRead(currentVersion:)`` for an enforcement change made on an old revision and
    /// ``MarfaError/validation(code:message:details:server:)`` for a value the server refuses.
    public func updateConfig(
        _ change: ConfigChange, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> InstanceConfig {
        let data = try await ownerWrite(
            "PATCH", "/config", body: .object(change.body(replacing: false)), instanceID: instanceID, timeout: timeout)
        return try connectorParse("the settings", data, InstanceConfig.init)
    }

    /// Replaces every setting with `replacement`: a setting it leaves out goes back to its default.
    ///
    /// ``ConfigChange/clear(_:)`` has no effect here, since a setting that is not named is cleared already. Refusals as
    /// ``updateConfig(_:expecting:timeout:)``.
    public func replaceConfig(
        _ replacement: ConfigChange, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> InstanceConfig {
        let data = try await ownerWrite(
            "PUT", "/config", body: .object(replacement.body(replacing: true)), instanceID: instanceID, timeout: timeout
        )
        return try connectorParse("the settings", data, InstanceConfig.init)
    }

    /// Every stored setting with its value, default and rule.
    ///
    /// Needs `config.manage` or `instance.read`.
    public func settings(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> SettingsListing {
        let data = try await send("GET", "/config/settings", timeout: timeout)
        return try connectorParse("the settings list", data) { object in
            SettingsListing(
                settings: try object.entries("data").map {
                    SettingEntry(
                        key: try $0.text("key"), description: try $0.text("description"),
                        value: $0["value"] ?? .null, defaultValue: $0["default"] ?? .null,
                        stored: $0["stored"] ?? .null, rule: try $0.text("rule"),
                        isUnreadable: try $0.optionalFlag("unreadable") ?? false, together: try $0.texts("together"),
                        isSecret: try $0.flag("secret"), isSet: try $0.optionalFlag("set"))
                },
                rules: try object.entries("rules").map {
                    .init(
                        name: try $0.text("name"), description: try $0.text("description"), keys: try $0.texts("keys"))
                },
                startOnly: try object.entries("start_only").map {
                    .init(
                        name: try $0.text("name"), description: try $0.text("description"),
                        isSecret: try $0.flag("secret"), isSet: try $0.flag("set"))
                })
        }
    }
}

extension InstanceConfig {
    fileprivate init(_ object: JSONObject) throws {
        func rule(_ lever: JSONObject?, _ name: String) throws -> Enforcement.Rule? {
            try lever?.optionalObject(name).map {
                .init(types: try $0.texts("types"), sources: try $0.texts("sources"))
            }
        }
        let levers = try object.optionalObject("enforcement")
        let move = try object.optionalObject("sign_in_moved")
        self.init(
            instanceID: try object.text("instance_id"),
            enforcement: .init(
                strictMode: try levers?.optionalObject("strict_mode")?.texts("types"),
                sourceAllowlist: try rule(levers, "source_allowlist"), sourceFilter: try rule(levers, "source_filter")),
            enforcementRevision: try object.text("enforcement_revision"),
            typesWithoutWriter: try object.optionalTexts("types_without_writer") ?? [],
            secretsSet: try object.optionalTexts("secrets_set") ?? [],
            signInMoved: try move.map {
                SignInMove(
                    consequences: try $0.entries("consequences").map(AddressConsequence.init),
                    nextSteps: try $0.entries("next_steps").map {
                        guard let url = URL(string: try $0.text("url")) else { throw ConnectorReadFault() }
                        return AddressNextStep(
                            code: .init(rawValue: try $0.text("code")), sentence: try $0.text("sentence"), url: url)
                    })
            },
            members: object)
    }
}
