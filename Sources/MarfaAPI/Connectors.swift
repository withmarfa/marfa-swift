import Foundation
import Marfa

/// A connector registration: a program outside Marfa that runs a plugin's connector under the key its host minted.
public struct Connector: Sendable, Hashable, Identifiable {
    public let id: String
    /// The ID of the API key the connector registered under.
    public let keyID: String
    public let source: String
    public let name: String
    public let description: String?
    public let registeredAt: Date
    public let updatedAt: Date
    public let lastHeartbeatAt: Date?
    /// The types whose items the connector holds read only, putting back any edit made in Marfa.
    public let readOnlyTypes: [String]
    /// The most recently reported run, or `nil` where it has reported none.
    public let lastRun: ConnectorRun?
    /// The source's current problems, in the order the server answered them.
    public let problems: [ConnectorProblem]
    /// When the hold on the connector lapses, or `nil` where no process holds it.
    public let holdExpiresAt: Date?
    public let hostSandbox: ConnectorHostSandbox?
}

/// A problem a connector reported for its source.
public struct ConnectorProblem: Sendable, Hashable {
    /// The connector's own key for the problem, kept byte for byte.
    public let key: String
    public let message: String
}

/// A run a connector reported.
public struct ConnectorRun: Sendable, Hashable, Identifiable {
    public enum Outcome: Sendable, Hashable {
        case succeeded
        case failed
        /// An outcome this build does not know, as the server names it.
        case other(String)

        init(_ text: String) {
            switch text {
            case "succeeded": self = .succeeded
            case "failed": self = .failed
            default: self = .other(text)
            }
        }
    }

    public let id: String
    public let connectorID: String
    public let outcome: Outcome
    public let startedAt: Date
    public let finishedAt: Date
    public let summary: String?
    public let error: String?
    /// When the server recorded the run.
    public let reportedAt: Date
}

/// One page of a connector's runs, newest reported first.
public struct ConnectorRunPage: Sendable, Hashable {
    public let runs: [ConnectorRun]
    /// Pass this as `after` for the next page; `nil` on the last.
    ///
    /// A page can be short, or empty, with more to follow, so stop only when this is `nil`.
    public let next: String?
}

/// What a source with no registered connector keeps, as ``Server/removePlugin(named:expecting:timeout:)`` or a restore
/// leaves it.
public struct KeptConnectorSource: Sendable, Hashable, Identifiable {
    public let source: String
    /// The installed plugin whose connector holds the source and needs what is kept when it next runs, or `nil`.
    public let plugin: String?
    public let hasState: Bool
    public let agreements: Int
    public let purgedLinks: Int

    public var id: String { source }
}

extension Server {
    /// Every source that no connector is registered for and that keeps a state document, agreements or purged links,
    /// ordered by code.
    ///
    /// Needs `connectors.manage`, and Marfa 0.0.192 or later.
    public func keptConnectorSources(timeout: Duration = Server.defaultTimeout) async throws(MarfaError)
        -> [KeptConnectorSource]
    {
        let call = "the kept sources"
        let data = try await send("GET", "/connectors/kept", timeout: timeout)
        let page = try connectorParse(call, data) { object in
            (try object.entries("data").map(KeptConnectorSource.init), object)
        }
        try wholeAnswer(call, page.1)
        return page.0
    }

    /// Deletes for good the source's state document, agreements and purged links; its items, name and mark stay.
    ///
    /// A connector of ``KeptConnectorSource/plugin`` starts from nothing and may send or bring in everything again, with
    /// older values after a restore. With no plugin, the items count as the owner's unless another connector claims the
    /// source, so a connector that syncs the owner's items can send, change and delete them.
    ///
    /// Needs `connectors.manage`, and Marfa 0.0.192 or later. Throws ``ConnectorRefusal/sourceNotFound`` and
    /// ``ConnectorRefusal/sourceRegistered(connectorID:)``.
    @discardableResult
    public func deleteKeptConnectorSource(
        _ source: String, expecting instanceID: String? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> KeptConnectorSource {
        let path = "/connectors/kept/\(try Server.connectorID(source, "a source's code"))"
        let data = try await connectorWrite("DELETE", path, instanceID: instanceID, timeout: timeout)
        return try connectorParse("the removal of a kept source", data, KeptConnectorSource.init)
    }

    /// The connector registrations the sign-in can read, newest first: every one with `connectors.manage`, else the
    /// sign-in's own.
    public func connectors(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> [Connector] {
        let data = try await send("GET", "/connectors", timeout: timeout)
        let call = "the connectors"
        let page: ConnectorPageWire = try connectorDecode(call, data)
        let problems = try connectorParse(call, data) { try $0.entries("data").map(Server.problems(of:)) }
        guard problems.count == page.data.count else {
            throw .decoding(message: "\(origin) answered \(call) in a form this build cannot read")
        }
        return zip(page.data, problems).map { $0.model(problems: $1) }
    }

    /// The connector registration `id`, with its last heartbeat, last run and any hold on it.
    ///
    /// Throws ``ConnectorRefusal/connectorNotFound`` for an ID no registration has, and for another key's registration
    /// without `connectors.manage`.
    public func connector(id: String, timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> Connector {
        let data = try await send(
            "GET", "/connectors/\(try Server.connectorID(id, "a connector's ID"))", timeout: timeout)
        let wire: ConnectorWire = try connectorDecode("a connector", data)
        return wire.model(problems: try connectorParse("a connector", data, Server.problems(of:)))
    }

    /// The runs the connector `id` reported, newest first, one page at a time.
    ///
    /// `limit` is 1 to 200, and the server's default applies when it is `nil`. Throws
    /// ``MarfaError/invalid(message:)`` before a request is sent for a `limit` outside that, and
    /// ``ConnectorRefusal/connectorNotFound`` as ``connector(id:timeout:)`` does.
    public func connectorRuns(
        id: String, after cursor: String? = nil, limit: Int? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> ConnectorRunPage {
        let path = "/connectors/\(try Server.connectorID(id, "a connector's ID"))/runs"
        var query: [URLQueryItem] = []
        if let limit {
            guard (1...200).contains(limit) else { throw .invalid(message: "a page of runs holds 1 to 200") }
            query.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let data = try await send("GET", path, query: query, timeout: timeout)
        let page: RunPageWire = try connectorDecode("a connector's runs", data)
        return ConnectorRunPage(runs: page.data.map(\.model), next: page.nextCursor)
    }
}

extension Server {
    // JSONDecoder keeps one of two keys equal under Unicode normalization; a problem's key is opaque, so read its bytes.
    fileprivate static func problems(of connector: JSONObject) throws -> [ConnectorProblem] {
        guard let object = connector["problems"]?.object else { throw ConnectorReadFault() }
        return try object.members.map { member in
            guard let message = member.value.string else { throw ConnectorReadFault() }
            return ConnectorProblem(key: member.key, message: message)
        }
    }
}

extension KeptConnectorSource {
    fileprivate init(_ object: JSONObject) throws {
        self.init(
            source: try object.text("source"), plugin: try object.optionalText("plugin"),
            hasState: try object.flag("state"), agreements: try object.count("agreements"),
            purgedLinks: try object.count("purged_links"))
    }
}

private struct ConnectorPageWire: Decodable {
    let data: [ConnectorWire]
}

private struct RunWire: Decodable {
    let id: String
    let connectorId: String
    let outcome: String
    let startedAt: Date
    let finishedAt: Date
    let summary: String?
    let error: String?
    let reportedAt: Date

    enum CodingKeys: String, CodingKey {
        case id, outcome, summary, error
        case connectorId = "connector_id"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case reportedAt = "reported_at"
    }

    var model: ConnectorRun {
        ConnectorRun(
            id: id, connectorID: connectorId, outcome: .init(outcome), startedAt: startedAt, finishedAt: finishedAt,
            summary: summary, error: error, reportedAt: reportedAt)
    }
}

private struct RunPageWire: Decodable {
    let data: [RunWire]
    let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case data
        case nextCursor = "next_cursor"
    }
}

private struct ConnectorWire: Decodable {
    let id: String
    let keyId: String
    let source: String
    let name: String
    let description: String?
    let registeredAt: Date
    let updatedAt: Date
    let lastHeartbeatAt: Date?
    let readOnlyTypes: [String]
    let lastRun: RunWire?
    let holdExpiresAt: Date?
    let hostSandbox: SandboxWire?

    enum CodingKeys: String, CodingKey {
        case id, source, name, description
        case keyId = "key_id"
        case registeredAt = "registered_at"
        case updatedAt = "updated_at"
        case lastHeartbeatAt = "last_heartbeat_at"
        case readOnlyTypes = "read_only_types"
        case lastRun = "last_run"
        case holdExpiresAt = "hold_expires_at"
        case hostSandbox = "host_sandbox"
    }

    func model(problems: [ConnectorProblem]) -> Connector {
        Connector(
            id: id, keyID: keyId, source: source, name: name, description: description, registeredAt: registeredAt,
            updatedAt: updatedAt, lastHeartbeatAt: lastHeartbeatAt, readOnlyTypes: readOnlyTypes,
            lastRun: lastRun?.model, problems: problems, holdExpiresAt: holdExpiresAt,
            hostSandbox: hostSandbox.map { .init(mode: .init($0.mode), warning: $0.warning) })
    }
}
