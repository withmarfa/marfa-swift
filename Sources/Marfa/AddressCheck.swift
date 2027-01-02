import Foundation
internal import MarfaTypes

/// What answers at an address, as ``Server/checkAddress(timeout:)`` reads it before a sign-in.
public enum AddressCheck: Sendable, Hashable {
    /// A Marfa with an owner, which signs in at this address.
    case signIn
    /// A Marfa with no owner, which signs in at this address: a browser sign-in opens its setup code page, and the
    /// person who enters the code becomes its owner.
    case claim
    /// A Marfa with no owner and no sign-in address of its own, so it refuses a claim from another computer.
    ///
    /// Where the Marfa runs, set its address, such as with `MARFA_CLAIM_ADDRESS` or `marfa setup open --address`, then
    /// check again.
    case claimNeedsAddress
    /// A Marfa that signs in at `address`, which is not the address checked.
    ///
    /// Sign in, or claim it when `hasOwner` is `false`, at `address`. A Marfa with an owner and no sign-in address of
    /// its own names `http://localhost:<port>`, which only its own computer reaches.
    case otherAddress(URL, hasOwner: Bool)
    /// A Marfa older than this package opens, which runs the release `served`; it needs `oldest` or later.
    case tooOld(served: String, oldest: String)
    /// A Marfa newer than this package, which speaks the contract `served`: the app needs updating.
    case tooNew(served: UInt64)
    /// A Marfa that could not read its database, so it cannot say whether it has an owner. Check again later.
    case ownerUnknown
    /// Something answered, but not as a Marfa does, for the reason given.
    case notMarfa(reason: String)
    /// Nothing answered.
    case unreachable(Unreachable)

    /// Why nothing answered at an address.
    public struct Unreachable: Sendable, Hashable, CustomStringConvertible {
        public enum Reason: Sendable, Hashable {
            /// No server has the address's name.
            case notFound
            /// The computer at the address refused the connection.
            case refused
            /// No answer came within the check's time limit.
            case timedOut
            /// This device is offline.
            case offline
            /// The server's certificate is not one this device trusts.
            case untrustedCertificate
            /// The check was canceled.
            case canceled
            /// Another failure, which ``Unreachable/error`` names.
            case other
        }

        public let reason: Reason
        /// The failure as the system gave it.
        public let error: URLError

        public init(_ error: URLError) {
            self.error = error
            switch error.code {
            case .cannotFindHost, .dnsLookupFailed: reason = .notFound
            case .cannotConnectToHost: reason = .refused
            case .timedOut: reason = .timedOut
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: reason = .offline
            case .serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .serverCertificateHasBadDate,
                .serverCertificateNotYetValid, .clientCertificateRejected, .secureConnectionFailed:
                reason = .untrustedCertificate
            case .cancelled: reason = .canceled
            default: reason = .other
            }
        }

        /// A sentence a person can read.
        public var description: String {
            switch reason {
            case .notFound: "No server has this address."
            case .refused: "The server refused the connection."
            case .timedOut: "The server didn’t answer in time."
            case .offline: "This device is offline."
            case .untrustedCertificate: "The server’s certificate isn’t trusted."
            case .canceled: "The check was canceled."
            case .other: "The server couldn’t be reached: \(error.localizedDescription)"
            }
        }
    }
}

extension Server {
    /// The oldest Marfa release this package opens.
    ///
    /// A working copy refuses an older server with ``MarfaError/serverTooOld(served:oldest:message:)``, naming the same
    /// release.
    public static let oldestRelease = "0.0.160"

    /// Reads what answers at the server's address, before a sign-in, with no credential.
    ///
    /// It reads `GET /`, then `GET /health` and the sign-in metadata, at the address's scheme, host and port, so a
    /// path, a trailing slash or capitals in the host make no difference. Each read may take `timeout`, so the whole
    /// check takes at most twice that. It never throws: a failure is ``AddressCheck/unreachable(_:)`` or
    /// ``AddressCheck/notMarfa(reason:)``, and a canceled check is unreachable with ``AddressCheck/Unreachable/Reason/canceled``.
    public func checkAddress(timeout: Duration = .seconds(5)) async -> AddressCheck {
        await checkAddress(timeout: timeout, session: SignInTransport.standard.session)
    }

    func checkAddress(
        timeout: Duration, session: URLSession,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async -> AddressCheck {
        guard let origin = Marfa.origin(of: url) else {
            return .notMarfa(reason: "\(url.absoluteString) is not an http or https address.")
        }
        let root: Fetched
        switch await Self.fetch("/", at: origin, session: session, timeout: timeout, sleep: sleep) {
        case .failed(let error): return .unreachable(.init(error))
        case .answered(let answer): root = answer
        }
        guard root.status == 200, let description = try? JSONDecoder().decode(RootWire.self, from: root.body),
            !description.instanceId.isEmpty
        else { return .notMarfa(reason: Self.notMarfa(origin, root, at: "/")) }
        if let served = description.version, Self.isTooOld(served) {
            return .tooOld(served: served, oldest: Self.oldestRelease)
        }
        let expected = UInt64(marfaContractVersion)
        if let contract = description.contract, contract != expected {
            return contract > expected
                ? .tooNew(served: contract)
                : .tooOld(served: description.version ?? "", oldest: Self.oldestRelease)
        }
        async let healthRead = Self.fetch("/health", at: origin, session: session, timeout: timeout, sleep: sleep)
        async let discoveryRead = Self.fetch(
            "/.well-known/oauth-authorization-server", at: origin, session: session, timeout: timeout, sleep: sleep)
        let (health, discovery) = await (healthRead, discoveryRead)
        let claimed: Bool?
        switch health {
        case .failed(let error): return .unreachable(.init(error))
        case .answered(let answer):
            guard [200, 503].contains(answer.status),
                let wire = try? JSONDecoder().decode(HealthClaimWire.self, from: answer.body)
            else { return .notMarfa(reason: Self.notMarfa(origin, answer, at: "/health")) }
            claimed = wire.claimed
        }
        let issuer: URL
        switch discovery {
        case .failed(let error): return .unreachable(.init(error))
        case .answered(let answer):
            guard answer.status == 200, let wire = try? JSONDecoder().decode(IssuerWire.self, from: answer.body),
                let named = URL(string: wire.issuer), Marfa.origin(of: named) != nil
            else { return .notMarfa(reason: Self.notMarfa(origin, answer, at: "its sign-in metadata")) }
            issuer = named
        }
        guard let claimed else { return .ownerUnknown }
        if Marfa.origin(of: issuer) == origin { return claimed ? .signIn : .claim }
        if !claimed, Self.isLoopback(address: issuer), !Self.isLoopback(address: url) {
            return .claimNeedsAddress
        }
        return .otherAddress(issuer, hasOwner: claimed)
    }

    private static func isLoopback(address: URL) -> Bool {
        isLoopback((address.host() ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
    }

    // The core's rule for `OLDEST_SERVER`: a release that is not three whole numbers, or `0.0.0`, which an unstamped
    // build answers, is not older.
    static func isTooOld(_ served: String) -> Bool {
        func numbers(_ release: String) -> [UInt64]? {
            let parts = release.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3 else { return nil }
            let values = parts.map { part in part.allSatisfy(\.isASCIIDigit) ? UInt64(part) : nil }
            return values.contains(nil) ? nil : values.compactMap(\.self)
        }
        guard let served = numbers(served), let oldest = numbers(oldestRelease), served != [0, 0, 0] else {
            return false
        }
        return served.lexicographicallyPrecedes(oldest)
    }

    private static func notMarfa(_ origin: String, _ answer: Fetched, at place: String) -> String {
        if (300..<400).contains(answer.status) {
            return
                "\(origin) answered \(answer.status) for \(place), sending the request elsewhere, as a Marfa doesn’t."
        }
        if answer.status != 200, answer.status != 503 {
            return "\(origin) answered \(answer.status) for \(place), as a Marfa doesn’t."
        }
        return "\(origin) answered \(place) with something other than what a Marfa sends."
    }

    private struct Fetched: Sendable {
        let status: Int
        let body: Data
    }

    private enum Read: Sendable {
        case answered(Fetched)
        case failed(URLError)
    }

    private static func fetch(
        _ path: String, at origin: String, session: URLSession, timeout: Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) async -> Read {
        guard let address = URL(string: origin + path) else { return .failed(URLError(.badURL)) }
        var asked = URLRequest(url: address)
        asked.setValue("application/json", forHTTPHeaderField: "Accept")
        let request = asked
        return await withTaskGroup(of: Read?.self) { group in
            group.addTask {
                do {
                    let (body, response) = try await session.data(for: request, delegate: RefusedRedirects.shared)
                    guard let http = response as? HTTPURLResponse else { return .failed(URLError(.badServerResponse)) }
                    return .answered(Fetched(status: http.statusCode, body: body))
                } catch let error as URLError {
                    return .failed(error)
                } catch {
                    return .failed(URLError(.cancelled))
                }
            }
            group.addTask {
                guard (try? await sleep(timeout)) != nil else { return nil }
                return .failed(URLError(.timedOut))
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? .failed(URLError(.cancelled))
        }
    }
}

private struct RootWire: Decodable {
    let version: String?
    let instanceId: String
    let contract: UInt64?
    enum CodingKeys: String, CodingKey {
        case version, contract
        case instanceId = "instance_id"
    }
}

private struct HealthClaimWire: Decodable {
    let status: String
    let claimed: Bool?
}

private struct IssuerWire: Decodable {
    let issuer: String
}

extension Character {
    fileprivate var isASCIIDigit: Bool { isASCII && isNumber }
}
