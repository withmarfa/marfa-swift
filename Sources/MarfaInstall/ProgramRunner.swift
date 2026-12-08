#if os(macOS)
import Darwin
import Dispatch
import Foundation
import Synchronization

struct ProgramRun: Sendable, Hashable {
    var executable: URL
    var arguments: [String]
    var environment: [String: String]
    var timeLimit: Duration
}

struct ProgramResult: Sendable, Hashable {
    enum End: Sendable, Hashable {
        case exited(Int32)
        case signaled(Int32)
        case timedOut
        case canceled
    }

    var end: End
    var output: [String]
    var errors: [String]

    var outputText: String { output.joined(separator: "\n") }
}

protocol ProgramRunner: Sendable {
    /// Runs `run` to its end, passing each line of its standard output to `line` as it comes.
    ///
    /// Throws only when the program cannot be started; a cancel or the time limit ends it with every process it started.
    func run(_ run: ProgramRun, line: @escaping @Sendable (String) -> Void) async throws(LaunchFailure) -> ProgramResult
}

struct LaunchFailure: Error, Sendable, Hashable {
    let message: String
}

extension URL {
    var plainPath: String {
        let path = path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

/// Starts each program in a process group of its own, so a cancel signals every process it started and nothing else.
struct SpawnedPrograms: ProgramRunner {
    var grace: Duration = .seconds(3)

    func run(_ run: ProgramRun, line: @escaping @Sendable (String) -> Void) async throws(LaunchFailure) -> ProgramResult
    {
        let process = try Spawned(run, line: line)
        let timer = Task {
            guard (try? await Task.sleep(for: run.timeLimit)) != nil else { return }
            process.stop(.timedOut, grace: grace)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await process.result()
        } onCancel: {
            process.stop(.canceled, grace: grace)
        }
    }
}

private final class Spawned: Sendable {
    private struct State {
        var reaped: Int32?
        var stoppedFor: ProgramResult.End?
        var output = Stream()
        var errors = Stream()
        var waiting: CheckedContinuation<ProgramResult, Never>?
        var delivered = false
    }

    struct Stream {
        var lines: [String] = []
        var partial = Data()
        var closed = false
    }

    private let pid: pid_t
    private let state = Mutex(State())
    private let line: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "so.marfa.install.program")
    private let exitSource: any DispatchSourceProcess
    private let handles = Mutex<[FileHandle]>([])

    init(_ run: ProgramRun, line: @escaping @Sendable (String) -> Void) throws(LaunchFailure) {
        self.line = line
        var output: [Int32] = [0, 0]
        var errors: [Int32] = [0, 0]
        guard pipe(&output) == 0 else { throw LaunchFailure(message: "no pipe could be made: \(Self.errnoText())") }
        guard pipe(&errors) == 0 else {
            close(output[0])
            close(output[1])
            throw LaunchFailure(message: "no pipe could be made: \(Self.errnoText())")
        }
        for descriptor in output + errors { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, output[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errors[1], 2)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attributes, 0)
        var everySignal = sigset_t()
        sigfillset(&everySignal)
        posix_spawnattr_setsigdefault(&attributes, &everySignal)
        var noSignal = sigset_t()
        sigemptyset(&noSignal)
        posix_spawnattr_setsigmask(&attributes, &noSignal)

        let path = run.executable.plainPath
        let arguments = ([path] + run.arguments).map { strdup($0) } + [nil]
        let environment = run.environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in arguments { free(pointer) }
            for pointer in environment { free(pointer) }
        }
        var child: pid_t = 0
        let spawned = posix_spawn(&child, path, &actions, &attributes, arguments, environment)
        close(output[1])
        close(errors[1])
        guard spawned == 0 else {
            close(output[0])
            close(errors[0])
            throw LaunchFailure(message: "\(path) could not be started: \(String(cString: strerror(spawned)))")
        }
        pid = child
        exitSource = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: queue)
        exitSource.setEventHandler { [weak self] in self?.reap(exited: true) }
        exitSource.activate()
        read(output[0], into: \.output, passing: true)
        read(errors[0], into: \.errors, passing: false)
        // A program that ended before the source was set up raises no event.
        queue.async { [weak self] in self?.reap(exited: false) }
    }

    func result() async -> ProgramResult {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> ProgramResult? in
                if let done = Self.finished(&state) { return done }
                state.waiting = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    // The group's number cannot belong to anyone else while its leader is unreaped, so every signal to the group is
    // sent before the leader is reaped, on `queue`, where the reaping happens.
    func stop(_ reason: ProgramResult.End, grace: Duration) {
        queue.async { [weak self] in
            guard let self else { return }
            let signalled = state.withLock { state -> Bool in
                guard state.reaped == nil, state.stoppedFor == nil else { return false }
                state.stoppedFor = reason
                return true
            }
            guard signalled else { return }
            kill(-pid, SIGTERM)
            kill(-pid, SIGCONT)
            queue.asyncAfter(deadline: .now() + grace.seconds) { [weak self] in
                guard let self, state.withLock({ $0.reaped == nil }) else { return }
                kill(-pid, SIGKILL)
            }
        }
    }

    private func reap(exited: Bool) {
        let (reaped, stopped) = state.withLock { ($0.reaped != nil, $0.stoppedFor != nil) }
        guard !reaped else { return }
        // A stopped program's children that outlive it, such as one ignoring SIGTERM, end with it.
        if exited, stopped { kill(-pid, SIGKILL) }
        var status: Int32 = 0
        // The exit event can come before the program can be waited for, so after it the wait blocks, briefly.
        var waited: pid_t
        repeat { waited = waitpid(pid, &status, exited ? 0 : WNOHANG) } while waited == -1 && errno == EINTR
        guard waited == pid else { return }
        exitSource.cancel()
        let now = state.withLock { state -> (CheckedContinuation<ProgramResult, Never>, ProgramResult)? in
            state.reaped = status
            return Self.take(&state)
        }
        if let now { now.0.resume(returning: now.1) }
        // A process that left the group can hold a pipe open after the program ends; its lines are not waited for.
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            let late = state.withLock { state -> (CheckedContinuation<ProgramResult, Never>, ProgramResult)? in
                state.output.closed = true
                state.errors.closed = true
                return Self.take(&state)
            }
            for handle in handles.withLock({ $0 }) { handle.readabilityHandler = nil }
            handles.withLock { $0 = [] }
            if let late { late.0.resume(returning: late.1) }
        }
    }

    private func read(_ descriptor: Int32, into stream: WritableKeyPath<State, Stream> & Sendable, passing: Bool) {
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        handles.withLock { $0.append(handle) }
        handle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            if data.isEmpty { handle.readabilityHandler = nil }
            let (lines, ready) = state.withLock {
                state -> ([String], (CheckedContinuation<ProgramResult, Never>, ProgramResult)?) in
                guard !state[keyPath: stream].closed else { return ([], nil) }
                var lines: [String] = []
                if data.isEmpty {
                    if !state[keyPath: stream].partial.isEmpty {
                        lines.append(Self.text(state[keyPath: stream].partial))
                        state[keyPath: stream].partial = Data()
                    }
                    state[keyPath: stream].closed = true
                } else {
                    state[keyPath: stream].partial.append(data)
                    while let end = state[keyPath: stream].partial.firstIndex(of: UInt8(ascii: "\n")) {
                        let start = state[keyPath: stream].partial.startIndex
                        lines.append(Self.text(state[keyPath: stream].partial[start..<end]))
                        state[keyPath: stream].partial.removeSubrange(start...end)
                    }
                }
                state[keyPath: stream].lines.append(contentsOf: lines)
                return (lines, Self.take(&state))
            }
            if passing { for line in lines { self.line(line) } }
            if let ready { ready.0.resume(returning: ready.1) }
        }
    }

    private static func take(_ state: inout State) -> (CheckedContinuation<ProgramResult, Never>, ProgramResult)? {
        guard let waiting = state.waiting, let done = finished(&state) else { return nil }
        state.waiting = nil
        return (waiting, done)
    }

    private static func finished(_ state: inout State) -> ProgramResult? {
        guard !state.delivered, let status = state.reaped, state.output.closed, state.errors.closed else { return nil }
        state.delivered = true
        let end: ProgramResult.End =
            if let stopped = state.stoppedFor { stopped } else if status & 0x7f == 0 {
                .exited((status >> 8) & 0xff)
            } else { .signaled(status & 0x7f) }
        return ProgramResult(end: end, output: state.output.lines, errors: state.errors.lines)
    }

    private static func text(_ data: some DataProtocol) -> String {
        var text = String(decoding: data, as: UTF8.self)
        if text.hasSuffix("\r") { text.removeLast() }
        return text
    }

    private static func errnoText() -> String { String(cString: strerror(errno)) }
}

extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
#endif
