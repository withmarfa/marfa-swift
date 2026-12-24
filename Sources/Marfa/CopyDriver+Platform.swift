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

// The ways out of this machine, the one a new connection prefers first. A VPN that carries only some addresses comes
// after the interface that carries the rest.
struct NetworkRoute: Sendable, Equatable {
    var interfaces: [Int]
    var gateways: Set<NWEndpoint>
}

extension NetworkRoute {
    init?(_ path: NWPath) {
        guard path.status == .satisfied else { return nil }
        // In order of preference: https://developer.apple.com/documentation/network/nwpath/availableinterfaces
        let first = path.availableInterfaces.first
        // On macOS 27.2 an IPv4 gateway names no interface, so another interface's cannot be told apart.
        let gateways = path.gateways.filter { $0.interface == nil || $0.interface == first }
        self.init(interfaces: path.availableInterfaces.map(\.index), gateways: Set(gateways))
    }
}

// macOS 27.2 reports an unchanged path again as often as every few seconds, so a report alone is no change.
struct RouteChanges: Sendable {
    private var heard = false
    private var route: NetworkRoute?

    // `nil` is a network that cannot be used. The first report only says where things stand.
    mutating func hear(_ reported: NetworkRoute?) -> Bool {
        defer { (heard, route) = (true, reported) }
        return heard && reported != nil && reported != route
    }
}

protocol PathWatching: Sendable {
    func start(_ report: @escaping @Sendable (NetworkRoute?) -> Void) -> PlatformWatch
}

struct NetworkPaths: PathWatching {
    func start(_ report: @escaping @Sendable (NetworkRoute?) -> Void) -> PlatformWatch {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { report(NetworkRoute($0)) }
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
        func start(_ report: @escaping @Sendable (NetworkRoute?) -> Void) -> PlatformWatch { PlatformWatch {} }
    }

    func start(_ driver: CopyDriver) -> [PlatformWatch] {
        let hear: @Sendable (PlatformSignal) -> Void = { [weak driver] signal in
            guard let driver else { return }
            Task { await driver.hear(signal) }
        }
        var watches = [paths.start { [weak driver] in driver?.hear($0) }]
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
            (center, NSApplication.willResignActiveNotification, .resigned)
        ] + (workspace.map { [($0, NSWorkspace.didWakeNotification, PlatformSignal.reachable)] } ?? [])
        #elseif canImport(UIKit)
        [
            (center, UIApplication.willResignActiveNotification, .resigned),
            (center, UIApplication.didEnterBackgroundNotification, .resigned),
            (center, UIApplication.willEnterForegroundNotification, .reachable),
        ]
        #else
        []
        #endif
    }
}
