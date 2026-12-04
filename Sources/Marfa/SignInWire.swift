import CryptoKit
import Foundation
import Synchronization

struct SignInTransport: Sendable {
    var session: URLSession
    var timeLimit: Duration = .seconds(30)
    // Stays well within two `leaseLifetime`s, which a caller waiting for the lease gives up after, and at least
    // `timeLimit`, since a retry is sent only when `timeLimit` of it is left.
    var requestLimit: Duration = .seconds(60)
    var signOutHold: Duration { requestLimit * 5 }
    var leaseLifetime: Duration = .seconds(60)
    var leasePoll: Duration = .milliseconds(100)
    var leaseWait = LeaseWait()
    var leaseClock: @Sendable () -> UInt64 = RenewalLease.uptime
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var now: @Sendable () -> Date = { Date() }
    var bundleIdentifier: String? = Bundle.main.bundleIdentifier

    static let standard: SignInTransport = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        return SignInTransport(session: URLSession(configuration: configuration))
    }()

    func prepared(_ request: URLRequest) -> URLRequest {
        var request = request
        ContractHeader.apply(to: &request, path: request.url?.path ?? "")
        return request
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: prepared(request), delegate: RefusedRedirects.shared)
    }

    func dataTask(
        for request: URLRequest, completion: @escaping @Sendable (Data?, URLResponse?, (any Error)?) -> Void
    ) -> URLSessionDataTask {
        let task = session.dataTask(with: prepared(request), completionHandler: completion)
        task.delegate = RefusedRedirects.shared
        return task
    }
}

// A followed redirect would send the sign-in's tokens or code to another address, so the redirect itself is the answer.
private final class RefusedRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = RefusedRedirects()

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

let deviceCodeGrant = "urn:ietf:params:oauth:grant-type:device_code"

// `scheme://host[:port]`, lowercased, with the scheme's default port left out.
package func origin(of url: URL) -> String? {
    guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
        let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty
    else { return nil }
    let shown = host.contains(":") ? "[\(host)]" : host
    switch (scheme, url.port) {
    case (_, nil), ("http", 80), ("https", 443): return "\(scheme)://\(shown)"
    case (_, let port?): return "\(scheme)://\(shown):\(port)"
    }
}

// One keychain item holds all of it, so a reader never sees a token beside another sign-in's client.
struct KeptSignIn: Codable, Sendable, Equatable {
    var clientId: String
    var grantTypes: [String]
    var redirect: String?
    var accessToken: String
    var refreshToken: String?
    var scope: String?
    var tokenEndpoint: String
    var revocationEndpoint: String?
    // A renewal's request was cut off with no answer, or answered 200 with tokens that could not be read, so the
    // server may hold a refresh token this sign-in does not.
    var uncertain = false
    // Set while no renewal holds the lease: a renewal's process ended, or its lease was lost, before the answer was
    // recorded.
    var renewing = false

    var mayBeRotated: Bool { uncertain || renewing }

    enum CodingKeys: String, CodingKey {
        case clientId = "client_id"
        case grantTypes = "grant_types"
        case redirect
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case scope
        case tokenEndpoint = "token_endpoint"
        case revocationEndpoint = "revocation_endpoint"
        case uncertain
        case renewing
    }
}

extension KeptSignIn {
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        clientId = try values.decode(String.self, forKey: .clientId)
        grantTypes = try values.decode([String].self, forKey: .grantTypes)
        redirect = try values.decodeIfPresent(String.self, forKey: .redirect)
        accessToken = try values.decode(String.self, forKey: .accessToken)
        refreshToken = try values.decodeIfPresent(String.self, forKey: .refreshToken)
        scope = try values.decodeIfPresent(String.self, forKey: .scope)
        tokenEndpoint = try values.decode(String.self, forKey: .tokenEndpoint)
        revocationEndpoint = try values.decodeIfPresent(String.self, forKey: .revocationEndpoint)
        uncertain = try values.decodeIfPresent(Bool.self, forKey: .uncertain) ?? false
        renewing = try values.decodeIfPresent(Bool.self, forKey: .renewing) ?? false
    }
}

// The server holds an app's `app.<vendor>` namespaces and the keys it minted against this client, so the next sign-in
// asks to use it again.
struct KeptClient: Codable, Sendable, Equatable {
    var clientId: String
    var grantTypes: [String]
    var redirect: String?
    // When a sign-out began that may still be ending the client's grant, which would end a new sign-in on it too.
    var endingSince: Date?

    init(_ kept: KeptSignIn, endingSince: Date? = nil) {
        clientId = kept.clientId
        grantTypes = kept.grantTypes
        redirect = kept.redirect
        self.endingSince = endingSince
    }
}

final class EndingClients: Sendable {
    static let shared = EndingClients()

    private struct Ending: Hashable {
        let place: SignInPlace
        let clientId: String
    }

    private let counts = Mutex<[Ending: Int]>([:])

    func begin(_ clientId: String, at place: SignInPlace) {
        counts.withLock { $0[Ending(place: place, clientId: clientId), default: 0] += 1 }
    }

    func end(_ clientId: String, at place: SignInPlace) {
        let ending = Ending(place: place, clientId: clientId)
        counts.withLock { counts in
            let left = (counts[ending] ?? 1) - 1
            counts[ending] = left > 0 ? left : nil
        }
    }

    func holds(_ clientId: String, at place: SignInPlace) -> Bool {
        counts.withLock { $0[Ending(place: place, clientId: clientId)] != nil }
    }
}

struct SignInPlace: Sendable, Hashable {
    let keychain: Keychain
    let service: String
    let account: String

    var leaseAccount: String { "\(account) renewing" }

    var clientAccount: String { "\(account) client" }

    // A dropped client is held back while a sign-out of this process ends its grant, and for `hold` from the start of
    // any other. A start after `now` counts for nothing, so a wrong clock holds none back long.
    func client(at now: Date, hold: Duration) throws -> KeptClient? {
        if let kept = try read() { return KeptClient(kept) }
        guard let data = try clientData(), let client = try? JSONDecoder().decode(KeptClient.self, from: data) else {
            return nil
        }
        if EndingClients.shared.holds(client.clientId, at: self) { return nil }
        if let since = client.endingSince, (0..<hold.seconds).contains(now.timeIntervalSince(since)) { return nil }
        return client
    }

    func clientData() throws -> Data? {
        try keychain.data(service: service, account: clientAccount)
    }

    func read() throws -> KeptSignIn? {
        guard let data = try keychain.data(service: service, account: account) else { return nil }
        return try? JSONDecoder().decode(KeptSignIn.self, from: data)
    }

    func keep(_ kept: KeptSignIn) throws {
        try keychain.put(try JSONEncoder().encode(kept), service: service, account: account)
    }

    func drop() throws {
        if let kept = try? read() { remember(KeptClient(kept)) }
        try delete()
    }

    func delete() throws {
        try keychain.delete(service: service, account: account)
    }

    // A keychain that refuses the write keeps no client rather than an older one, so the next sign-in registers one.
    @discardableResult
    func remember(_ client: KeptClient) -> Data? {
        do {
            let data = try JSONEncoder().encode(client)
            try keychain.put(data, service: service, account: clientAccount)
            return data
        } catch {
            try? keychain.delete(service: service, account: clientAccount)
            return nil
        }
    }

    // Blocks while another holder has the lease; never call it on the main thread.
    func exclusively<T>(_ transport: SignInTransport, _ work: () throws -> T) throws -> T {
        let lease: RenewalLease
        do {
            lease = try RenewalLease.take(self, transport)
        } catch is RenewalLease.Held {
            throw SignInError.heldElsewhere
        }
        defer { lease.release() }
        return try work()
    }
}

extension Duration {
    var seconds: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}

struct Discovery: Sendable, Decodable {
    let issuer: String
    let authorizationEndpoint: String
    let tokenEndpoint: String
    let deviceAuthorizationEndpoint: String
    let registrationEndpoint: String
    let revocationEndpoint: String?
    let authorizationResponseIssParameterSupported: Bool?

    enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case deviceAuthorizationEndpoint = "device_authorization_endpoint"
        case registrationEndpoint = "registration_endpoint"
        case revocationEndpoint = "revocation_endpoint"
        case authorizationResponseIssParameterSupported = "authorization_response_iss_parameter_supported"
    }

    // RFC 9207 section 2.4, compared as plain strings against `issuer`.
    func accepts(issuer returned: String?) -> Bool {
        guard let returned else { return authorizationResponseIssParameterSupported != true }
        return returned == issuer
    }

    static func read(_ server: String, _ transport: SignInTransport) async throws(SignInError) -> Discovery {
        guard let at = URL(string: "\(server)/.well-known/oauth-authorization-server") else {
            throw .unreadable(message: "\(server) is not an address a sign-in can use")
        }
        return try parse(try await send(URLRequest(url: at), transport, forDiscovery: true), from: server)
    }

    // RFC 8414 section 3.3: the issuer must be the server it was read from, since the app is about to send a
    // person's approval to the addresses it names.
    static func parse(_ answer: Answer, from server: String) throws(SignInError) -> Discovery {
        guard answer.status == 200 else { throw answer.refusal() }
        let discovery: Discovery
        do {
            discovery = try JSONDecoder().decode(Discovery.self, from: answer.body)
        } catch {
            throw .unreadable(message: "the sign-in metadata at \(server) is not one this package reads")
        }
        guard let issuer = URL(string: discovery.issuer).flatMap(origin(of:)), issuer == server else {
            throw .unreadable(message: "\(server) names \(discovery.issuer) as its issuer, so it is not signed in to")
        }
        let doors = [
            discovery.authorizationEndpoint, discovery.tokenEndpoint, discovery.deviceAuthorizationEndpoint,
            discovery.registrationEndpoint,
        ]
        for door in doors + [discovery.revocationEndpoint].compactMap(\.self)
        where URL(string: door).flatMap(origin(of:)) != server {
            throw .unreadable(message: "\(server) sends a sign-in to \(door), off its own address")
        }
        return discovery
    }
}

struct Answer: Sendable {
    let status: Int
    let body: Data
    let retryAfter: Duration?

    var object: [String: Any]? { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] }

    // A redirect's body is never read for a code, so a redirect is refused as `http_<status>` and never taken for a
    // pending, slowed or ended grant.
    private var refusalObject: [String: Any]? { status >= 400 ? object : nil }

    var oauthError: String? { refusalObject?["error"] as? String }

    var code: String? {
        if let oauthError { return oauthError }
        return (refusalObject?["error"] as? [String: Any])?["code"] as? String
    }

    var message: String {
        guard let object = refusalObject else { return "the server answered \(status)" }
        if let text = object["error_description"] as? String { return text }
        if let text = (object["error"] as? [String: Any])?["message"] as? String { return text }
        return "the server answered \(status)"
    }

    func refusal() -> SignInError {
        .refused(code: code ?? "http_\(status)", message: message)
    }

    init(status: Int, body: Data, headers: [AnyHashable: Any]) {
        self.status = status
        self.body = body
        let header = headers.first { ($0.key as? String)?.lowercased() == "retry-after" }?.value as? String
        retryAfter = header.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }.map { .seconds($0) }
    }
}

func formRequest(_ url: String, _ fields: [(String, String)]) throws(SignInError) -> URLRequest {
    guard let at = URL(string: url) else { throw .unreadable(message: "\(url) is not an address") }
    var request = URLRequest(url: at)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    var form = URLComponents()
    form.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) }
    // `URLComponents` leaves `+` alone in a query, which a form body reads as a space.
    let encoded = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B") ?? ""
    request.httpBody = Data(encoded.utf8)
    return request
}

func send(_ request: URLRequest, _ transport: SignInTransport, forDiscovery: Bool = false)
    async throws(SignInError) -> Answer
{
    do {
        let (body, response) = try await transport.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SignInError.unreadable(message: "the server's answer is not HTTP")
        }
        return Answer(status: http.statusCode, body: body, headers: http.allHeaderFields)
    } catch let error as SignInError {
        throw error
    } catch is CancellationError {
        throw .canceled
    } catch let error as URLError where error.code == .cancelled {
        throw .canceled
    } catch {
        if forDiscovery, let urlError = error as? URLError {
            switch urlError.code {
            case .cannotFindHost, .dnsLookupFailed:
                throw .discoveryTransport(reason: .dnsFailure)
            case .cannotConnectToHost, .timedOut:
                throw .discoveryTransport(reason: .connectionFailed)
            case .serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .serverCertificateHasBadDate,
                .serverCertificateNotYetValid:
                throw .discoveryTransport(reason: .untrustedCertificate)
            default: break
            }
        }
        throw .unavailable(message: "the server could not be reached: \(error.localizedDescription)")
    }
}

struct TokenAnswer: Decodable {
    let accessToken: String
    let refreshToken: String?
    let scope: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case scope
    }

    static func read(_ answer: Answer) throws(SignInError) -> TokenAnswer {
        guard let token = try? JSONDecoder().decode(TokenAnswer.self, from: answer.body), !token.accessToken.isEmpty
        else { throw .unreadable(message: "the token answer is not one this package reads") }
        return token
    }
}

struct ProofKey: Sendable {
    let verifier: String
    let challenge: String

    init() {
        verifier = randomText()
        challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }
}

func randomText() -> String {
    var generator = SystemRandomNumberGenerator()
    return base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
}

func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}
