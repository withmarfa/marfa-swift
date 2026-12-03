import Darwin
import Foundation
import Synchronization

struct LeaseWait: Sendable {
    var now: @Sendable () -> UInt64 = RenewalLease.uptime
    var sleep: @Sendable (Duration) -> Void = { Thread.sleep(forTimeInterval: $0.seconds) }

    func remaining(until moment: UInt64) -> Int {
        let current = now()
        return moment > current ? Int(clamping: moment - current) : 0
    }
}

// A holder's turn to renew or write a sign-in, across this process and every process that shares the keychain.
//
// The keychain refuses a second item under one service and account, so whichever process adds the lease item first
// holds the lease. The item's label names when the lease lapses, so one left by a dead process is taken over once it
// lapses, and the holder moves the lapse on every third of the lifetime.
//
// The lapse is on the uptime clock with the boot's identifier beside it. That clock stops while the device sleeps,
// as the heartbeat does, so a holder never wakes to a lapsed lease, and a changed wall clock never lengthens one.
//
// Every change names the label it expects, a compare-and-swap, so a holder whose lease lapsed and was taken changes
// nothing.
final class RenewalLease: Sendable {
    struct Held: Error {}

    private struct State {
        var label: String
        var lost = false
        var released = false
        var beat: (any DispatchSourceTimer)?
    }

    private let place: SignInPlace
    private let lifetime: Duration
    private let clock: @Sendable () -> UInt64
    private let poll: Duration
    private let wait: LeaseWait
    private let gate: DispatchSemaphore
    private let state: Mutex<State>

    private init(place: SignInPlace, transport: SignInTransport, label: String, gate: DispatchSemaphore) {
        self.place = place
        lifetime = transport.leaseLifetime
        clock = transport.leaseClock
        poll = transport.leasePoll
        wait = transport.leaseWait
        self.gate = gate
        state = Mutex(State(label: label))
        let beat = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        let every = DispatchTimeInterval.nanoseconds(Int(Self.nanoseconds(lifetime) / 3))
        beat.schedule(deadline: .now() + every, repeating: every)
        beat.setEventHandler { [weak self] in self?.heartbeat() }
        state.withLock { $0.beat = beat }
        beat.resume()
    }

    // A keychain error while looking at the lease item proves nothing about who holds it, so the look is retried until
    // a third of a lifetime of errors in a row or the wait ends. An error adding the item is final.
    //
    // How long this caller waits is its own matter, measured on the transport's `LeaseWait`, never on the clock leases
    // lapse on.
    //
    // Blocks the calling thread while it waits; never call it on the main thread.
    static func take(_ place: SignInPlace, _ transport: SignInTransport) throws -> RenewalLease {
        let lifetime = transport.leaseLifetime
        let wait = transport.leaseWait
        let giveUp = wait.now() + nanoseconds(lifetime) * 2
        let gate = gate(for: place)
        guard gate.wait(timeout: .now() + .nanoseconds(wait.remaining(until: giveUp))) == .success else {
            throw Held()
        }
        do {
            var failingSince: UInt64?
            while true {
                let mine = label(lapsingAt: transport.leaseClock() + nanoseconds(lifetime))
                if try place.keychain.add(label: mine, service: place.service, account: place.leaseAccount) {
                    return RenewalLease(place: place, transport: transport, label: mine, gate: gate)
                }
                do {
                    let free = try clearIfFree(place, lifetime: lifetime, now: transport.leaseClock())
                    failingSince = nil
                    if free { continue }
                } catch {
                    let since = failingSince ?? wait.now()
                    failingSince = since
                    if wait.now() >= min(giveUp, since + nanoseconds(lifetime) / 3) { throw error }
                }
                if wait.now() >= giveUp { throw Held() }
                wait.sleep(transport.leasePoll)
            }
        } catch {
            gate.signal()
            throw error
        }
    }

    private static func clearIfFree(_ place: SignInPlace, lifetime: Duration, now: UInt64) throws -> Bool {
        guard let held = try place.keychain.label(service: place.service, account: place.leaseAccount) else {
            return true
        }
        guard lapsed(held, lifetime: lifetime, now: now) else { return false }
        try place.keychain.delete(label: held, service: place.service, account: place.leaseAccount)
        return true
    }

    // A lease that lapsed but that no other holder took is still this holder's. A keychain error while moving the
    // lapse on proves nothing about who holds it, so the move is retried, since the caller may hold an answer the
    // server spent a refresh token on. Another holder cannot take the lease while `work` runs, since a full lifetime
    // is left and the heartbeat waits.
    func whileHeld<T>(_ work: () throws -> T) throws -> T? {
        let giveUp = wait.now() + Self.nanoseconds(lifetime) / 3
        var triedAgain = false
        while true {
            let attempt: Result<T?, any Error> = try state.withLock { state in
                guard !state.released, !state.lost else { return .success(nil) }
                do {
                    guard try moveLapseOn(&state) else { return .success(nil) }
                } catch {
                    return .failure(error)
                }
                return .success(try work())
            }
            switch attempt {
            case .success(let done): return done
            case .failure(let error):
                if triedAgain, wait.now() >= giveUp { throw error }
                triedAgain = true
                wait.sleep(poll)
            }
        }
    }

    func release() {
        let label: String? = state.withLock { state in
            guard !state.released else { return nil }
            state.released = true
            state.beat?.cancel()
            state.beat = nil
            return state.label
        }
        guard let label else { return }
        try? place.keychain.delete(label: label, service: place.service, account: place.leaseAccount)
        gate.signal()
    }

    private func heartbeat() {
        state.withLock { state in
            guard !state.released, !state.lost else { return }
            // A keychain that failed for a moment proves nothing about who holds the lease; the next beat tries again.
            _ = try? moveLapseOn(&state)
        }
    }

    private func moveLapseOn(_ state: inout State) throws -> Bool {
        let moved = Self.label(lapsingAt: clock() + Self.nanoseconds(lifetime))
        if try place.keychain.relabel(
            from: state.label, to: moved, service: place.service, account: place.leaseAccount)
        {
            state.label = moved
            return true
        }
        state.lost = true
        state.beat?.cancel()
        state.beat = nil
        return false
    }

    // `CLOCK_UPTIME_RAW` is `mach_absolute_time()`, which Dispatch runs the heartbeat on: the same in every process,
    // stopped while the device sleeps.
    static func uptime() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    static let bootSession: String = {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return "unknown" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }()

    // `<holder> <boot session> <lapses at>`, the last on the lease's clock.
    static func label(lapsingAt lapse: UInt64) -> String {
        "\(UUID().uuidString) \(bootSession) \(lapse)"
    }

    // A lapse more than one lifetime ahead was never written on this boot's clock: it is left from before a restart.
    static func lapsed(_ label: String, lifetime: Duration, now: UInt64) -> Bool {
        let parts = label.split(separator: " ")
        guard parts.count == 3, parts[1] == bootSession, let lapses = UInt64(parts[2]) else { return true }
        return lapses <= now || lapses > now + nanoseconds(lifetime)
    }

    static func nanoseconds(_ duration: Duration) -> UInt64 {
        let (seconds, attoseconds) = duration.components
        return UInt64(max(0, seconds)) * 1_000_000_000 + UInt64(max(0, attoseconds) / 1_000_000_000)
    }

    private static let gates = Mutex<[SignInPlace: DispatchSemaphore]>([:])

    private static func gate(for place: SignInPlace) -> DispatchSemaphore {
        gates.withLock { gates in
            if let gate = gates[place] { return gate }
            let gate = DispatchSemaphore(value: 1)
            gates[place] = gate
            return gate
        }
    }
}
