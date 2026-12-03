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

    private struct Item {
        var data: Data
        var label: String?
    }

    private struct Key: Hashable {
        let service: String
        let account: String
    }

    private struct State {
        var items: [Key: Item] = [:]
        var readFailure: OSStatus?
        var writeFailure: OSStatus?
        var reads = 0
    }

    private final class Items: KeychainBackend {
        let state = Mutex(State())

        private func read<T>(_ work: (State) -> T) throws -> T {
            try state.withLock {
                $0.reads += 1
                if let status = $0.readFailure { throw Keychain.Failure(status: status) }
                return work($0)
            }
        }

        private func write<T>(_ work: (inout State) -> T) throws -> T {
            try state.withLock {
                if let status = $0.writeFailure { throw Keychain.Failure(status: status) }
                return work(&$0)
            }
        }

        func data(service: String, account: String) throws -> Data? {
            try read { $0.items[Key(service: service, account: account)]?.data }
        }

        func put(_ data: Data, service: String, account: String) throws {
            try write {
                let key = Key(service: service, account: account)
                $0.items[key, default: Item(data: data, label: nil)].data = data
            }
        }

        func delete(service: String, account: String) throws {
            try write { _ = $0.items.removeValue(forKey: Key(service: service, account: account)) }
        }

        func holds(service: String, account: String?) throws -> Bool {
            try read { state in
                state.items.keys.contains { $0.service == service && (account == nil || $0.account == account) }
            }
        }

        func add(label: String, service: String, account: String) throws -> Bool {
            try write {
                let key = Key(service: service, account: account)
                guard $0.items[key] == nil else { return false }
                $0.items[key] = Item(data: Data(), label: label)
                return true
            }
        }

        func label(service: String, account: String) throws -> String? {
            try read { state in state.items[Key(service: service, account: account)].map { $0.label ?? "" } }
        }

        func delete(label: String, service: String, account: String) throws {
            try write {
                let key = Key(service: service, account: account)
                if $0.items[key]?.label == label { $0.items.removeValue(forKey: key) }
            }
        }

        func relabel(from: String, to: String, service: String, account: String) throws -> Bool {
            try write {
                let key = Key(service: service, account: account)
                guard $0.items[key]?.label == from else { return false }
                $0.items[key]?.label = to
                return true
            }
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
