import Foundation
import Security
import Synchronization

/// Keys and sign-ins kept as generic passwords, under a service and account the app chooses.
public struct Keychain: Sendable, Hashable {
    /// A Security framework call that did not succeed.
    public struct Failure: Error, Hashable, LocalizedError, CustomStringConvertible {
        public let status: OSStatus

        public init(status: OSStatus) {
            self.status = status
        }

        public var errorDescription: String? { description }

        public var description: String {
            (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)"
        }
    }

    /// The user's default keychain on macOS, usually the login keychain, and the app's own keychain on iOS.
    public static let system = Keychain(identity: "system")

    /// The data protection keychain, in `accessGroup`: a keychain access group or app group the app's
    /// entitlements name, such as `ABCDE12345.com.example.notes`, so an app and its extensions share what
    /// it keeps.
    ///
    /// On macOS the app needs the `keychain-access-groups` entitlement, or an app group, authorized by a provisioning
    /// profile, and the data protection keychain exists only in a user login context. Without them its calls throw a
    /// ``Failure`` (Apple's TN3137, "On Mac keychains").
    public init(accessGroup: String) {
        self.init(identity: "group \(accessGroup)") { query, _ in
            query[kSecUseDataProtectionKeychain] = true
            query[kSecAttrAccessGroup] = accessGroup
        }
        dataProtection = true
    }

    /// A keychain that keeps what the app puts in it only in this process's memory, for a Debug build or a test that
    /// signs in without the system keychain.
    ///
    /// Every ``Authorization`` and ``KeychainKeyStore`` given it in one run shares what it holds. It is empty when the app
    /// starts and gone when the app quits, so the app signs in again each run.
    public static let memory = Keychain(identity: "memory", backend: KeptInMemory())

    let identity: String

    // Whether items go to the data protection keychain, which honors an item's accessibility.
    private(set) var dataProtection: Bool = {
        #if os(macOS)
        false
        #else
        true
        #endif
    }()

    let backend: (any KeychainBackend)?

    let narrow: @Sendable (_ query: inout [CFString: Any], _ forNewItem: Bool) throws -> Void

    init(
        identity: String = UUID().uuidString,
        narrow: @escaping @Sendable (inout [CFString: Any], Bool) throws -> Void = { _, _ in }
    ) {
        self.identity = identity
        self.narrow = narrow
        backend = nil
    }

    package init(identity: String = UUID().uuidString, backend: any KeychainBackend) {
        self.identity = identity
        self.backend = backend
        narrow = { _, _ in }
    }

    public static func == (lhs: Keychain, rhs: Keychain) -> Bool { lhs.identity == rhs.identity }
    public func hash(into hasher: inout Hasher) { hasher.combine(identity) }

    public func save(key: String, service: String, account: String) throws {
        try put(Data(key.utf8), service: service, account: account)
    }

    public func key(service: String, account: String) throws -> String? {
        try data(service: service, account: account).map { String(decoding: $0, as: UTF8.self) }
    }

    /// With no `account`, whether any account holds a key under `service`.
    ///
    /// Reads attributes only, never the secret, so it never prompts.
    public func holds(service: String, account: String? = nil) throws -> Bool {
        if let backend { return try backend.holds(service: service, account: account) }
        return try attributes(service: service, account: account) != nil
    }

    public func delete(service: String, account: String) throws {
        if let backend { return try backend.delete(service: service, account: account) }
        let status = SecItemDelete(try searching(service: service, account: account) as CFDictionary)
        if status != errSecItemNotFound { try Self.check(status) }
    }

    func data(service: String, account: String) throws -> Data? {
        if let backend { return try backend.data(service: service, account: account) }
        var query = try searching(service: service, account: account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        return found as? Data
    }

    // A new item is readable after the device's first unlock, so a renewal can run in the background.
    func put(_ data: Data, service: String, account: String) throws {
        if let backend { return try backend.put(data, service: service, account: account) }
        let status = SecItemUpdate(
            try searching(service: service, account: account) as CFDictionary,
            [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = Self.item(service: service, account: account)
            item[kSecValueData] = data
            if dataProtection { item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }
            try narrow(&item, true)
            try Self.check(SecItemAdd(item as CFDictionary, nil))
        } else {
            try Self.check(status)
        }
    }

    func add(label: String, service: String, account: String) throws -> Bool {
        if let backend { return try backend.add(label: label, service: service, account: account) }
        var item = Self.item(service: service, account: account)
        item[kSecAttrLabel] = label
        item[kSecValueData] = Data()
        if dataProtection { item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }
        try narrow(&item, true)
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem { return false }
        try Self.check(status)
        return true
    }

    func label(service: String, account: String) throws -> String? {
        if let backend { return try backend.label(service: service, account: account) }
        guard let found = try attributes(service: service, account: account) else { return nil }
        return found[kSecAttrLabel as String] as? String ?? ""
    }

    func delete(label: String, service: String, account: String) throws {
        if let backend { return try backend.delete(label: label, service: service, account: account) }
        var query = try searching(service: service, account: account)
        query[kSecAttrLabel] = label
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecItemNotFound { try Self.check(status) }
    }

    func relabel(from: String, to: String, service: String, account: String) throws -> Bool {
        if let backend { return try backend.relabel(from: from, to: to, service: service, account: account) }
        var query = try searching(service: service, account: account)
        query[kSecAttrLabel] = from
        let status = SecItemUpdate(query as CFDictionary, [kSecAttrLabel: to] as CFDictionary)
        if status == errSecItemNotFound { return false }
        try Self.check(status)
        return true
    }

    private func attributes(service: String, account: String?) throws -> [String: Any]? {
        var query = try searching(service: service, account: account)
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        return found as? [String: Any] ?? [:]
    }

    private static func item(service: String, account: String?) -> [CFString: Any] {
        var item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
        if let account { item[kSecAttrAccount] = account }
        return item
    }

    private func searching(service: String, account: String?) throws -> [CFString: Any] {
        var query = Self.item(service: service, account: account)
        try narrow(&query, false)
        return query
    }

    private static func check(_ status: OSStatus) throws {
        if status != errSecSuccess { throw Failure(status: status) }
    }
}

package protocol KeychainBackend: Sendable {
    func data(service: String, account: String) throws -> Data?
    func put(_ data: Data, service: String, account: String) throws
    func delete(service: String, account: String) throws
    func holds(service: String, account: String?) throws -> Bool
    func add(label: String, service: String, account: String) throws -> Bool
    func label(service: String, account: String) throws -> String?
    func delete(label: String, service: String, account: String) throws
    func relabel(from: String, to: String, service: String, account: String) throws -> Bool
}

package final class KeptInMemory: KeychainBackend {
    private struct Key: Hashable {
        let service: String
        let account: String
    }

    private struct Item {
        var data: Data
        var label: String?
    }

    private let items = Mutex<[Key: Item]>([:])

    package init() {}

    package func data(service: String, account: String) throws -> Data? {
        items.withLock { $0[Key(service: service, account: account)]?.data }
    }

    package func put(_ data: Data, service: String, account: String) throws {
        items.withLock { $0[Key(service: service, account: account), default: Item(data: data)].data = data }
    }

    package func delete(service: String, account: String) throws {
        items.withLock { _ = $0.removeValue(forKey: Key(service: service, account: account)) }
    }

    package func holds(service: String, account: String?) throws -> Bool {
        items.withLock { $0.keys.contains { $0.service == service && (account == nil || $0.account == account) } }
    }

    package func add(label: String, service: String, account: String) throws -> Bool {
        items.withLock {
            let key = Key(service: service, account: account)
            guard $0[key] == nil else { return false }
            $0[key] = Item(data: Data(), label: label)
            return true
        }
    }

    package func label(service: String, account: String) throws -> String? {
        items.withLock { $0[Key(service: service, account: account)].map { $0.label ?? "" } }
    }

    package func delete(label: String, service: String, account: String) throws {
        items.withLock {
            let key = Key(service: service, account: account)
            if $0[key]?.label == label { $0.removeValue(forKey: key) }
        }
    }

    package func relabel(from: String, to: String, service: String, account: String) throws -> Bool {
        items.withLock {
            let key = Key(service: service, account: account)
            guard $0[key]?.label == from else { return false }
            $0[key]?.label = to
            return true
        }
    }
}
