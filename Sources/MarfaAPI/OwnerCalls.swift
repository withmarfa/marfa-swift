import Foundation
import Marfa

protocol WireName: Hashable {
    static var known: [(name: String, value: Self)] { get }
    static func unknown(_ name: String) -> Self
    var unknownName: String? { get }
}

extension WireName {
    init(wire name: String) {
        self = Self.known.first { $0.name == name }?.value ?? Self.unknown(name)
    }

    var wire: String {
        unknownName ?? Self.known.first { $0.value == self }?.name ?? ""
    }
}

extension Server {
    func ownerID(_ id: String, _ what: String) throws(MarfaError) -> String {
        guard !id.isEmpty else { throw .invalid(message: "\(what) is not empty") }
        return Server.segment(id)
    }

    func ownerPage(after cursor: String?, limit: Int?, maximum: Int, _ what: String) throws(MarfaError)
        -> [URLQueryItem]
    {
        var query =
            try Server.queryNumber("limit", limit, in: 1...maximum, what: "a page of \(what)").map { [$0] } ?? []
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        return query
    }
}

extension JSONObject {
    func levels(_ key: String) throws -> [String: AccessLevel] {
        guard let object = self[key]?.object else { throw ConnectorReadFault() }
        var levels: [String: AccessLevel] = [:]
        for member in object.members {
            guard let name = member.value.string else { throw ConnectorReadFault() }
            levels[member.key] = AccessLevel(rawValue: name)
        }
        return levels
    }

    func next() throws -> String? { try optionalText("next_cursor") }
}

extension JSONValue {
    static func texts(_ values: [String]) -> JSONValue { .array(values.map(JSONValue.string)) }

    static func levels(_ levels: [String: AccessLevel]) -> JSONValue {
        .object(
            JSONObject(
                members: levels.sorted { $0.key < $1.key }.map {
                    JSONMember(key: $0.key, value: .string($0.value.rawValue))
                }))
    }
}

/// A change to a value that can also be cleared.
public enum Replacement<Value: Sendable & Hashable>: Sendable, Hashable {
    case set(Value)
    case clear
}

extension Optional {
    func member(_ key: String, _ encode: (Wrapped) -> JSONValue) -> [JSONMember] {
        map { [JSONMember(key: key, value: encode($0))] } ?? []
    }
}

extension Replacement {
    static func member(_ replacement: Replacement<Value>?, _ key: String, _ encode: (Value) -> JSONValue)
        -> [JSONMember]
    {
        switch replacement {
        case nil: []
        case .clear?: [JSONMember(key: key, value: .null)]
        case .set(let value)?: [JSONMember(key: key, value: encode(value))]
        }
    }
}

/// An access a key or an app can hold on a kind of thing, as the server names it.
public enum AccessLevel: Sendable, Hashable, WireName {
    case read
    case write
    /// No access, which a type map can state to cut off a type a wider entry would give.
    case none
    /// A level this build does not know, as the server names it.
    case other(String)

    static let known: [(name: String, value: AccessLevel)] = [("read", .read), ("write", .write), ("none", .none)]
    static func unknown(_ name: String) -> AccessLevel { .other(name) }
    var unknownName: String? { if case .other(let name) = self { name } else { nil } }

    public init(rawValue: String) { self.init(wire: rawValue) }
    public var rawValue: String { wire }
}
