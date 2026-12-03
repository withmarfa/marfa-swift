import Foundation

/// Where an app keeps the key for each Marfa server between launches.
///
/// A store keeps one key for each server, as ``account(for:)`` writes the address: addresses that differ only in the
/// case of the scheme or host, in naming the scheme's default port, or in a trailing `/` are one server, and a user or
/// password is never part of the account.
public protocol KeyStore: Sendable {
    /// Keeps `key` for the server at `address`, replacing the one kept.
    func save(_ key: String, for address: URL) throws

    /// The key kept for `address`, or `nil` where none is kept.
    ///
    /// It throws where one is kept and cannot be read, such as for a locked keychain or a refused prompt. That is not a
    /// lost key, so an app must not ask the person to connect again.
    func key(for address: URL) throws -> String?

    /// Forgets the key kept for `address`. Where none is kept, nothing happens.
    func delete(for address: URL) throws
}

extension KeyStore {
    /// The address of a server written one way, which a store keeps its key under: the scheme and host in lowercase,
    /// no user or password, no port where it is the scheme's default, and no trailing `/`.
    public static func account(for address: URL) -> String {
        guard var parts = URLComponents(url: address, resolvingAgainstBaseURL: true) else {
            return address.absoluteString
        }
        parts.scheme = parts.scheme?.lowercased()
        parts.user = nil
        parts.password = nil
        parts.percentEncodedHost = parts.percentEncodedHost?.lowercased()
        switch (parts.scheme, parts.port) {
        case ("http", 80), ("https", 443): parts.port = nil
        default: break
        }
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        parts.percentEncodedPath = path
        return parts.string ?? address.absoluteString
    }
}

/// The keys of an app, as generic passwords in a ``Keychain``, one account for each server, named by
/// ``KeyStore/account(for:)``.
public struct KeychainKeyStore: KeyStore {
    /// The service the keys are kept under: the app's bundle identifier followed by `.marfa-key`, so a build with its
    /// own, such as a Debug build, never reads or replaces the installed app's keys.
    ///
    /// A process with no bundle identifier uses `so.marfa.swift.` followed by its process name.
    public static var defaultService: String {
        service(bundleIdentifier: Bundle.main.bundleIdentifier, processName: ProcessInfo.processInfo.processName)
    }

    static func service(bundleIdentifier: String?, processName: String) -> String {
        let identity: String
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            identity = bundleIdentifier
        } else {
            identity = "so.marfa.swift.\(processName)"
        }
        return "\(identity).marfa-key"
    }

    public let service: String
    private let keychain: Keychain

    public init(keychain: Keychain = .system, service: String = KeychainKeyStore.defaultService) {
        self.keychain = keychain
        self.service = service
    }

    public func save(_ key: String, for address: URL) throws {
        try keychain.save(key: key, service: service, account: Self.account(for: address))
    }

    public func key(for address: URL) throws -> String? {
        try keychain.key(service: service, account: Self.account(for: address))
    }

    public func delete(for address: URL) throws {
        try keychain.delete(service: service, account: Self.account(for: address))
    }
}
