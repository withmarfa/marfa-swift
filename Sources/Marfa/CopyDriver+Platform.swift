import Foundation
import Network
import Synchronization

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

enum PlatformSignal: Sendable {
    case resigned
    case terminating
    case reachable
}

final class PlatformWatch: Sendable {
    private let stopping: Mutex<(@Sendable () -> Void)?>

    init(_ stop: @escaping @Sendable () -> Void) {
        stopping = Mutex(stop)
    }

    func stop() {
        stopping.withLock { stop in
            stop?()
            stop = nil
        }
    }
}

protocol PathWatching: Sendable {
    func start(_ satisfied: @escaping @Sendable () -> Void) -> PlatformWatch
}

struct NetworkPaths: PathWatching {
    func start(_ satisfied: @escaping @Sendable () -> Void) -> PlatformWatch {
        let monitor = NWPathMonitor()
        let first = Mutex(true)
        monitor.pathUpdateHandler = { path in
            let initial = first.withLock { first in
                defer { first = false }
                return first
            }
            if !initial, path.status == .satisfied { satisfied() }
        }
        monitor.start(queue: DispatchQueue(label: "marfa.copy-driver.path"))
        return PlatformWatch { monitor.cancel() }
    }
}

struct PlatformSignals: Sendable {
    var paths: any PathWatching
    var center: NotificationCenter
    var workspace: NotificationCenter?

    static var live: PlatformSignals {
        #if canImport(AppKit)
        PlatformSignals(paths: NetworkPaths(), center: .default, workspace: NSWorkspace.shared.notificationCenter)
        #else
        PlatformSignals(paths: NetworkPaths(), center: .default, workspace: nil)
        #endif
    }

    static let silent = PlatformSignals(paths: NoPaths(), center: NotificationCenter(), workspace: nil)

    private struct NoPaths: PathWatching {
        func start(_ satisfied: @escaping @Sendable () -> Void) -> PlatformWatch { PlatformWatch {} }
    }

    func start(_ driver: CopyDriver) -> [PlatformWatch] {
        let hear: @Sendable (PlatformSignal) -> Void = { [weak driver] signal in
            guard let driver else { return }
            if case .terminating = signal {
                let done = DispatchSemaphore(value: 0)
                Task.detached {
                    await driver.hear(signal)
                    done.signal()
                }
                _ = done.wait(timeout: .now() + 3)
            } else {
                Task { await driver.hear(signal) }
            }
        }
        var watches = [paths.start { hear(.reachable) }]
        for (center, name, signal) in notifications {
            let observer = center.addObserver(forName: name, object: nil, queue: nil) { _ in hear(signal) }
            nonisolated(unsafe) let token = observer
            watches.append(PlatformWatch { center.removeObserver(token) })
        }
        return watches
    }

    private var notifications: [(NotificationCenter, Notification.Name, PlatformSignal)] {
        #if canImport(AppKit)
        [
            (center, NSApplication.willResignActiveNotification, .resigned),
            (center, NSApplication.willTerminateNotification, .terminating),
        ] + (workspace.map { [($0, NSWorkspace.didWakeNotification, PlatformSignal.reachable)] } ?? [])
        #elseif canImport(UIKit)
        [
            (center, UIApplication.willResignActiveNotification, .resigned),
            (center, UIApplication.didEnterBackgroundNotification, .resigned),
            (center, UIApplication.willTerminateNotification, .terminating),
            (center, UIApplication.willEnterForegroundNotification, .reachable),
        ]
        #else
        []
        #endif
    }
}
