import Foundation
import MarfaTestSupport
import Security

@testable import Marfa

/// A new keychain file outside the user's search list, removed when `body` ends.
///
/// Turns off keychain prompts for the whole test process, the login keychain's included, and never turns
/// them back on: a call that would ask a person fails instead.
func inIsolatedKeychainAsync(_ body: (Keychain, URL) async throws -> Void) async throws {
    try await withTaskExecutorPreference(KeychainThreads.shared) {
        let isolated = try IsolatedKeychain()
        defer { isolated.remove() }
        try await body(isolated.keychain, isolated.file)
    }
}

// Every call to a keychain file waits for one lock in Security (macOS 27), so on the cooperative pool these tests
// would hold every thread for seconds, and no other test's task could run.
private final class KeychainThreads: TaskExecutor {
    static let shared = KeychainThreads()
    private let queue = CoreQueue(limit: 8)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.perform { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

private struct IsolatedKeychain {
    let folder: URL
    let file: URL
    let created: SecKeychain
    let keychain: Keychain

    init() throws {
        SecKeychainSetUserInteractionAllowed(false)
        var allowed: DarwinBoolean = true
        SecKeychainGetUserInteractionAllowed(&allowed)
        precondition(!allowed.boolValue, "a keychain call in this process could wait on a person")

        folder = TestRun.folder.appending(path: "marfa-keychain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "keys.keychain-db")
        self.file = file
        let password = UUID().uuidString

        var created: SecKeychain?
        let status = SecKeychainCreate(file.path, UInt32(password.utf8.count), password, false, nil, &created)
        guard status == errSecSuccess, let created else {
            try? FileManager.default.removeItem(at: folder)
            throw Keychain.Failure(status: status)
        }
        self.created = created

        // Opened for each call rather than held, so the closure stays `Sendable` without a reference the
        // compiler cannot check. Unlocked with its own password, so a keychain that locked itself is never
        // unlocked by asking a person.
        keychain = Keychain { query, forNewItem in
            var opened: SecKeychain?
            try check(SecKeychainOpen(file.path, &opened))
            guard let opened else { throw Keychain.Failure(status: errSecNoSuchKeychain) }
            try check(SecKeychainUnlock(opened, UInt32(password.utf8.count), password, true))
            if forNewItem {
                query[kSecUseKeychain] = opened
            } else {
                query[kSecMatchSearchList] = [opened]
            }
        }
    }

    func remove() {
        SecKeychainDelete(created)
        try? FileManager.default.removeItem(at: folder)
    }
}

private func check(_ status: OSStatus) throws {
    if status != errSecSuccess { throw Keychain.Failure(status: status) }
}

extension Keychain {
    /// This keychain's place as another process sharing it holds it: the same items under an identity of its own.
    ///
    /// A keychain a test keeps in memory keeps its backend. Built from `narrow` alone it would read the login
    /// keychain.
    func another() -> Keychain {
        if let backend { return Keychain(backend: backend) }
        return Keychain(narrow: narrow)
    }

    /// This keychain, equal to it, running `inspect` before each query, which may throw.
    ///
    /// A keychain kept in memory narrows no query, so `inspect` would never run on it: it is refused rather than
    /// left unwatched.
    func inspecting(_ inspect: @escaping @Sendable (inout [CFString: Any], Bool) throws -> Void) -> Keychain {
        precondition(backend == nil, "a keychain kept in memory runs no query hook; use a KeychainBackend")
        let narrow = narrow
        return Keychain(identity: identity) { query, forNewItem in
            try inspect(&query, forNewItem)
            try narrow(&query, forNewItem)
        }
    }
}
