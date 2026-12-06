import Foundation
import Marfa

struct ConnectorReadFault: Error {}

extension Server {
    static func pluginPath(_ name: String, _ tail: String = "") throws(MarfaError) -> String {
        guard name.unicodeScalars.count <= 64, name.wholeMatch(of: /[a-z][a-z0-9]*(-[a-z0-9]+)*/) != nil else {
            throw .invalid(
                message: "a plugin's name is lowercase words and numbers joined by hyphens, up to 64 characters")
        }
        return "/plugins/\(segment(name))\(tail)"
    }

    static func connectorID(_ id: String, _ what: String) throws(MarfaError) -> String {
        guard !id.isEmpty else { throw .invalid(message: "\(what) is not empty") }
        return segment(id)
    }

    static func instanceHeaders(_ instanceID: String?) throws(MarfaError) -> [String: String] {
        guard let instanceID else { return [:] }
        guard ItemID.isValid(instanceID) else {
            throw .invalid(message: "an instance's ID is a lowercase UUIDv7")
        }
        return ["X-Marfa-Instance-Id": instanceID]
    }

    func connectorWrite(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: JSONValue? = nil, instanceID: String?,
        timeout: Duration
    ) async throws(MarfaError) -> Data {
        let headers = try Server.instanceHeaders(instanceID)
        let bytes: Data?
        do {
            bytes = try body.map { Data(try $0.json().utf8) }
        } catch {
            throw .invalid(message: "the request holds a value JSON cannot carry")
        }
        return try await send(method, path, query: query, headers: headers, body: bytes, timeout: timeout)
    }

    func connectorDecode<Wire: Decodable>(_ call: String, _ data: Data) throws(MarfaError) -> Wire {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            try ServerDates().decode(try decoder.singleValueContainer().decode(String.self))
        }
        do {
            return try decoder.decode(Wire.self, from: data)
        } catch {
            throw .decoding(message: "\(origin) answered \(call) in a form this build cannot read")
        }
    }

    // Reads the answer as ordered JSON, for the calls whose open members must come back exactly.
    func connectorParse<Model>(_ call: String, _ data: Data, _ read: (JSONObject) throws -> Model)
        throws(MarfaError) -> Model
    {
        do {
            guard case .object(let object) = try JSONValue(json: String(decoding: data, as: UTF8.self)) else {
                throw ConnectorReadFault()
            }
            return try read(object)
        } catch {
            throw .decoding(message: "\(origin) answered \(call) in a form this build cannot read")
        }
    }
}

extension JSONObject {
    func text(_ key: String) throws -> String {
        guard let value = self[key]?.string else { throw ConnectorReadFault() }
        return value
    }

    func optionalText(_ key: String) throws -> String? {
        switch self[key] {
        case nil, .null?: nil
        case .string(let value)?: value
        default: throw ConnectorReadFault()
        }
    }

    func count(_ key: String) throws -> Int {
        guard let value = self[key]?.integer, let count = Int(exactly: value) else { throw ConnectorReadFault() }
        return count
    }

    func date(_ key: String) throws -> Date {
        try ServerDates().decode(try text(key))
    }

    func optionalDate(_ key: String) throws -> Date? {
        try optionalText(key).map { try ServerDates().decode($0) }
    }

    func entries(_ key: String) throws -> [JSONObject] {
        guard let values = self[key]?.array else { throw ConnectorReadFault() }
        return try values.map {
            guard let object = $0.object else { throw ConnectorReadFault() }
            return object
        }
    }
}
