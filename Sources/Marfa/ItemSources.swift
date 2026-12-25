import Foundation

/// A source: the code that says what wrote an item, with the name and mark to show it by.
///
/// They belong to the server, so are read and set with a connection; a working copy holds neither.
public struct ItemSource: Sendable, Hashable, Identifiable {
    /// Where a source's ``name`` comes from.
    public enum NameOrigin: Sendable, Hashable {
        /// Set on the source with ``Server/updateSource(_:name:mark:expecting:timeout:)``.
        case set
        /// The name an app signed in to the server writes under this source with.
        case app
        /// The label of the key that holds the source as its own.
        case key
        /// Nothing names the source, so its code stands in.
        case code
        /// An origin this build does not know, as the server names it.
        case other(String)

        public init(rawValue: String) {
            switch rawValue {
            case "set": self = .set
            case "app": self = .app
            case "key": self = .key
            case "code": self = .code
            default: self = .other(rawValue)
            }
        }

        public var rawValue: String {
            switch self {
            case .set: "set"
            case .app: "app"
            case .key: "key"
            case .code: "code"
            case .other(let name): name
            }
        }
    }

    /// The source code, as an item carries it in `source`.
    public let code: String
    /// The name to show for the source; never empty.
    public let name: String
    public let nameOrigin: NameOrigin
    /// The icon ID to draw beside the name (`lucide:` or `simple-icons:`), or `nil`; draw it with `TypeIcon(id:)`.
    public let mark: String?

    public var id: String { code }

    public init(code: String, name: String, nameOrigin: NameOrigin, mark: String? = nil) {
        self.code = code
        self.name = name
        self.nameOrigin = nameOrigin
        self.mark = mark
    }
}

extension Server {
    /// The sources this key can see, ordered by code: its own, those it claims and those of items it can read, or every
    /// source the instance holds with `keys.manage`.
    public func sources(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> [ItemSource] {
        let page: SourcePageWire = try decode(try await send("GET", "/sources", timeout: timeout))
        return page.data.map(ItemSource.init)
    }

    /// The source `code`.
    ///
    /// Throws ``MarfaError/notFound(code:message:server:)`` for a source this key cannot see, unless it holds
    /// `keys.manage`.
    public func source(_ code: String, timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> ItemSource
    {
        ItemSource(
            try decode(
                try await send("GET", "/sources/\(Server.segment(code))", timeout: timeout))
                as SourceWire)
    }

    /// Changes the name or mark of the source `code` and answers the source as it now reads.
    ///
    /// A change left `nil` is not sent; ``SettingChange/clear`` removes the field, so the source shows the name its app
    /// or key gives it, or its code. A name is trimmed and is 1 to 200 UTF-16 code units with no control or
    /// bidirectional formatting character; a mark is an Iconify ID from a set Marfa pins.
    ///
    /// Throws:
    /// - ``MarfaError/validation(code:message:details:server:)`` with the code `validation_error` for a name, and with
    ///   `invalid_schema` for a mark, changing neither field.
    /// - ``MarfaError/forbidden(code:message:server:)`` for a source other than the key's own and those it claims,
    ///   without `keys.manage`.
    ///
    /// `instanceID` makes the server refuse with ``MarfaError/instanceChanged(message:server:)`` when another instance
    /// answers here, and change nothing.
    @discardableResult
    public func updateSource(
        _ code: String, name: SettingChange<String>? = nil, mark: SettingChange<String>? = nil,
        expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ItemSource {
        let headers = try Server.instanceHeaders(instanceID)
        var fields: [String: Any] = [:]
        switch name {
        case .set(let value)?: fields["name"] = value
        case .clear?: fields["name"] = NSNull()
        case nil: break
        }
        switch mark {
        case .set(let value)?: fields["mark"] = value
        case .clear?: fields["mark"] = NSNull()
        case nil: break
        }
        guard let body = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else {
            throw .invalid(message: "the source could not be written as json")
        }
        let answer: SourceWire = try decode(
            try await send(
                "PATCH", "/sources/\(Server.segment(code))", headers: headers, body: body, timeout: timeout))
        return ItemSource(answer)
    }
}

private struct SourceWire: Decodable {
    let source: String
    let name: String
    let nameFrom: String
    let mark: String?
    enum CodingKeys: String, CodingKey {
        case source, name, mark
        case nameFrom = "name_from"
    }
}

private struct SourcePageWire: Decodable {
    let data: [SourceWire]
}

extension ItemSource {
    fileprivate init(_ wire: SourceWire) {
        self.init(code: wire.source, name: wire.name, nameOrigin: .init(rawValue: wire.nameFrom), mark: wire.mark)
    }
}
