import Foundation
public import Marfa
@_exported public import MarfaTypes
import OpenAPIRuntime
import OpenAPIURLSession

extension Client {
    /// A client for `server`, which sends its key, or its credential's access token.
    ///
    /// With a credential, a refused access token is renewed once and the call sent again; once the server ends the
    /// sign-in, calls throw ``MarfaError/signedOut(origin:message:)``. A call never follows a redirect.
    ///
    /// `timeout` is how long a call waits for the server to send more, for the answer to start and between the
    /// parts of a streamed body. When it passes, the call throws ``MarfaError/network(message:)``. Raise it for a
    /// call that answers only when its work is done, such as `runHousekeeping`.
    public init(_ server: Server, timeout: Duration = .seconds(30)) {
        self.init(server, through: nil, timeout: timeout)
    }

    init(_ server: Server, through base: URLSession?, timeout: Duration) {
        let connection = Connection(base: base ?? server.signInSession, timeout: timeout)
        self.init(
            serverURL: server.url, configuration: Configuration(dateTranscoder: ServerDates()),
            transport: URLSessionTransport(configuration: .init(session: connection.session)),
            middlewares: [Access(server: server, connection: connection)])
    }
}

// The server writes milliseconds where it keeps them and a whole second without.
struct ServerDates: DateTranscoder {
    private static let whole = Date.ISO8601FormatStyle()
    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    static func text(_ date: Date) -> String {
        date.timeIntervalSince1970.rounded(.down) == date.timeIntervalSince1970
            ? whole.format(date) : fractional.format(date)
    }

    func encode(_ date: Date) throws -> String { Self.text(date) }

    func decode(_ text: String) throws -> Date {
        if let date = try? Self.fractional.parse(text) { return date }
        return try Self.whole.parse(text)
    }
}
