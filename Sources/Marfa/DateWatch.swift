import Foundation
import Synchronization

final class DateWatch: Sendable {
    private struct Held {
        var wait: Task<Void, Never>?
        var observers: [any NSObjectProtocol] = []
        var wasPast = false
    }

    private let held = Mutex(Held())
    private let clock: Feed.RefillClock

    init(clock: Feed.RefillClock) { self.clock = clock }

    // Runs `turned` at `next`, and when the system's clock or time zone changes; `nil` watches nothing. An instant
    // already past runs it once: a second one in a row would read forever.
    func watch(until next: Date?, _ turned: @escaping @Sendable () async -> Void) {
        guard let next else { return stop() }
        held.withLock { held in
            held.wait?.cancel()
            let left = next.timeIntervalSinceNow
            let isPast = left <= 0
            held.wait = isPast && held.wasPast ? nil : wait(.seconds(max(left, 0)), turned)
            held.wasPast = isPast
            guard held.observers.isEmpty else { return }
            held.observers = [.NSSystemClockDidChange, .NSSystemTimeZoneDidChange].map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                    Task { await turned() }
                }
            }
        }
    }

    func stop() {
        held.withLock { held in
            held.wait?.cancel()
            for observer in held.observers { NotificationCenter.default.removeObserver(observer) }
            held = Held()
        }
    }

    private func wait(_ left: Duration, _ turned: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        Task { @concurrent [clock] in
            do { try await clock.sleep(for: left) } catch { return }
            await turned()
        }
    }

    deinit { stop() }
}
