import Foundation
import Synchronization

/// The one folder every file a test process makes goes in, removed when the process ends.
///
/// A folder is named `<pid>-<uuid>` under `marfa-swift-tests` in the temporary directory, so a run that was
/// killed is told apart from one still going and cleared by the next run's sweep.
public enum TestRun {
    public static let rootName = "marfa-swift-tests"

    public static let folder: URL = {
        let root = FileManager.default.temporaryDirectory.appending(path: rootName, directoryHint: .isDirectory)
        sweep(root)
        let own = root.appending(path: "\(getpid())-\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        } catch {
            preconditionFailure("the tests cannot make their folder \(own.path(percentEncoded: false)): \(error)")
        }
        made.withLock { $0 = own }
        // A killed or crashed run never gets here; the next run's sweep clears it.
        atexit {
            guard let own = made.withLock({ $0 }) else { return }
            try? FileManager.default.removeItem(at: own)
            rmdir(own.deletingLastPathComponent().path(percentEncoded: false))
        }
        return own
    }()

    private static let made = Mutex<URL?>(nil)

    /// Removes the run folders in `root` whose process has ended.
    ///
    /// A folder not named for a process goes only once it is a day old. The folder of a live process is never touched.
    public static func sweep(_ root: URL, now: Date = .now, isAlive: (pid_t) -> Bool = processIsAlive) {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false))) ?? []
        for name in entries {
            let entry = root.appending(path: name, directoryHint: .isDirectory)
            if let pid = pid(named: name) {
                guard !isAlive(pid) else { continue }
            } else {
                let modified = try? entry.resourceValues(forKeys: [.contentModificationDateKey])
                guard let date = modified?.contentModificationDate, now.timeIntervalSince(date) > 24 * 60 * 60 else {
                    continue
                }
            }
            try? FileManager.default.removeItem(at: entry)
        }
    }

    private static func pid(named name: String) -> pid_t? {
        name.firstIndex(of: "-").flatMap { pid_t(name[..<$0]) }
    }

    // Only ESRCH means the process is gone: a process of another user answers EPERM and is alive.
    public static func processIsAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno != ESRCH
    }
}
