import Foundation
import Marfa

extension JSONObject {
    func optionalFlag(_ key: String) throws -> Bool? {
        switch self[key] {
        case nil, .null?: nil
        case .bool(let value)?: value
        default: throw ConnectorReadFault()
        }
    }

    func bytes(_ key: String) throws -> Int64 {
        guard let value = self[key]?.integer else { throw ConnectorReadFault() }
        return value
    }

    func optionalBytes(_ key: String) throws -> Int64? {
        switch self[key] {
        case nil, .null?: nil
        case .integer(let value)?: value
        default: throw ConnectorReadFault()
        }
    }

    func optionalCount(_ key: String) throws -> Int? {
        try optionalBytes(key).map {
            guard let count = Int(exactly: $0) else { throw ConnectorReadFault() }
            return count
        }
    }

    func number(_ key: String) throws -> Double {
        guard let value = self[key]?.number else { throw ConnectorReadFault() }
        return value
    }

    func optionalNumber(_ key: String) throws -> Double? {
        switch self[key] {
        case nil, .null?: nil
        case .integer(let value)?: Double(value)
        case .number(let value)?: value
        default: throw ConnectorReadFault()
        }
    }

    func object(_ key: String) throws -> JSONObject {
        guard let value = self[key]?.object else { throw ConnectorReadFault() }
        return value
    }

    func optionalObject(_ key: String) throws -> JSONObject? {
        switch self[key] {
        case nil, .null?: nil
        case .object(let value)?: value
        default: throw ConnectorReadFault()
        }
    }

    func optionalTexts(_ key: String) throws -> [String]? {
        switch self[key] {
        case nil, .null?: nil
        default: try texts(key)
        }
    }

    func optionalEntries(_ key: String) throws -> [JSONObject]? {
        switch self[key] {
        case nil, .null?: nil
        default: try entries(key)
        }
    }

    func counts(_ key: String) throws -> [String: Int] {
        var counted: [String: Int] = [:]
        for member in try object(key).members {
            guard let value = member.value.integer, let count = Int(exactly: value) else { throw ConnectorReadFault() }
            counted[member.key] = count
        }
        return counted
    }
}

extension Server {
    static func queryNumber(_ name: String, _ value: Int?, in range: ClosedRange<Int>, what: String)
        throws(MarfaError) -> URLQueryItem?
    {
        guard let value else { return nil }
        guard range.contains(value) else {
            throw .invalid(message: "\(what) is \(range.lowerBound) to \(range.upperBound)")
        }
        return URLQueryItem(name: name, value: String(value))
    }

    // A call that takes no cursor reads a whole answer; a server that names a next page would otherwise be read as short.
    func wholeAnswer(_ call: String, _ object: JSONObject) throws(MarfaError) {
        switch object["next_cursor"] {
        case nil, .null?: return
        default:
            throw .decoding(
                message: "\(origin) answered \(call) with a next page, which this call has no way to ask for")
        }
    }

    func wholeList<Model>(_ call: String, _ data: Data, _ read: (JSONObject) throws -> Model)
        throws(MarfaError) -> [Model]
    {
        let listing = try connectorParse(call, data) { object in
            (try object.entries("data").map(read), object)
        }
        try wholeAnswer(call, listing.1)
        return listing.0
    }

    func ownerWrite(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: JSONValue? = nil, instanceID: String? = nil,
        headers: [String: String] = [:], timeout: Duration
    ) async throws(MarfaError) -> Data {
        var headers = headers
        for (name, value) in try Server.instanceHeaders(instanceID) { headers[name] = value }
        let bytes: Data?
        do {
            bytes = try body.map { Data(try $0.json().utf8) }
        } catch {
            throw .invalid(message: "the request holds a value JSON cannot carry")
        }
        return try await send(method, path, query: query, headers: headers, body: bytes, timeout: timeout)
    }
}

// A restore has already happened by the time its report is read, so a field a server leaves out or words differently
// reads as none rather than turning a finished restore into an error.
extension JSONObject {
    func tolerantCount(_ key: String) -> Int {
        switch self[key] {
        case .integer(let value)?: Int(clamping: value)
        case .number(let value)?: value.isFinite ? Int(value) : 0
        default: 0
        }
    }

    func tolerantTexts(_ key: String) -> [String] {
        self[key]?.array?.compactMap(\.string) ?? []
    }

    func tolerantCounts(_ key: String) -> [String: Int] {
        var counted: [String: Int] = [:]
        for member in self[key]?.object?.members ?? [] {
            if let value = member.value.integer { counted[member.key] = Int(clamping: value) }
        }
        return counted
    }
}

extension ItemState {
    var wireName: String {
        switch self {
        case .active: "active"
        case .archived: "archived"
        case .trashed: "trashed"
        case .revoked: "revoked"
        }
    }
}
