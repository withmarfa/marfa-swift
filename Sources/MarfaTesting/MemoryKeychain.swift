#if DEBUG
import Foundation
import Marfa
import Security
import Synchronization

/// A ``Keychain`` that keeps its items in memory, so a test never touches a system keychain or raises a dialog.
///
/// Each instance is a place of its own.
public final class MemoryKeychain: Sendable {
    private let items: Items

    /// The keychain to give ``KeychainKeyStore``, ``Authorization`` and the rest of the package.
    public let keychain: Keychain

    public init() {
        let items = Items()
        self.items = items
        keychain = Keychain(backend: items)
    }

    /// Makes every read throw ``Keychain/Failure`` with `status`, until ``succeed()``.
    public func failReads(with status: OSStatus) {
        items.state.withLock { $0.readFailure = status }
    }

    /// Makes every write throw ``Keychain/Failure`` with `status`, until ``succeed()``.
    public func failWrites(with status: OSStatus) {
        items.state.withLock { $0.writeFailure = status }
    }

    /// How many reads it was asked for, refused ones included.
    public var reads: Int {
        items.state.withLock { $0.reads }
    }

    /// Stops failing reads and writes.
    public func succeed() {
        items.state.withLock {
            $0.readFailure = nil
            $0.writeFailure = nil
        }
    }

    /// Keeps a sign-in under `service`, as an approval would, with no browser and no server, and returns its credential.
    ///
    /// A renewal reaches no server. With no `refreshToken`, a refused access token ends the sign-in and calls throw
    /// ``MarfaError/signedOut(origin:message:)``. With one, the renewal throws ``MarfaError/network(message:)`` and
    /// keeps the sign-in.
    ///
    /// Throws ``SignInError/notAServer`` for an address that is not an `http` or `https` address with a host and no
    /// user or password, and a ``Keychain/Failure`` when the keychain refuses a read or write.
    public func signIn(
        to server: URL, service: String = "com.withmarfa.marfa-testing", accessToken: String = "memory-access-token",
        refreshToken: String? = nil, scopes: [String] = [], clientID: String = "marfa-testing"
    ) throws -> Credential {
        try Credential.keeping(
            accessToken: accessToken, refreshToken: refreshToken, scopes: scopes, server: server, keychain: keychain,
            service: service, session: Self.unreachable, clientID: clientID)
    }

    private static let unreachable: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Unreachable.self]
        return URLSession(configuration: configuration)
    }()

    private struct State {
        var readFailure: OSStatus?
        var writeFailure: OSStatus?
        var reads = 0
    }

    private final class Items: KeychainBackend {
        let state = Mutex(State())
        private let kept = KeptInMemory()

        private func read<T>(_ work: () throws -> T) throws -> T {
            let failure = state.withLock {
                $0.reads += 1
                return $0.readFailure
            }
            if let failure { throw Keychain.Failure(status: failure) }
            return try work()
        }

        private func write<T>(_ work: () throws -> T) throws -> T {
            if let failure = state.withLock({ $0.writeFailure }) { throw Keychain.Failure(status: failure) }
            return try work()
        }

        func data(service: String, account: String) throws -> Data? {
            try read { try kept.data(service: service, account: account) }
        }

        func put(_ data: Data, service: String, account: String) throws {
            try write { try kept.put(data, service: service, account: account) }
        }

        func delete(service: String, account: String) throws {
            try write { try kept.delete(service: service, account: account) }
        }

        func holds(service: String, account: String?) throws -> Bool {
            try read { try kept.holds(service: service, account: account) }
        }

        func add(label: String, service: String, account: String) throws -> Bool {
            try write { try kept.add(label: label, service: service, account: account) }
        }

        func label(service: String, account: String) throws -> String? {
            try read { try kept.label(service: service, account: account) }
        }

        func delete(label: String, service: String, account: String) throws {
            try write { try kept.delete(label: label, service: service, account: account) }
        }

        func relabel(from: String, to: String, service: String, account: String) throws -> Bool {
            try write { try kept.relabel(from: from, to: to, service: service, account: account) }
        }
    }

    private final class Unreachable: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
        override func stopLoading() {}
    }
}
#endif
