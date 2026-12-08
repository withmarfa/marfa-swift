#if os(macOS)
import Darwin
import Foundation
import Testing

@testable import MarfaInstall

private func shell(
    _ script: String, environment: [String: String] = ["PATH": "/usr/bin:/bin"], limit: Duration = .seconds(30)
)
    -> ProgramRun
{
    ProgramRun(
        executable: URL(filePath: "/bin/sh"), arguments: ["-c", script], environment: environment, timeLimit: limit)
}

private func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

@Suite(.timeLimit(.minutes(1)))
struct SpawnedProgramsTests {
    @Test func linesComeAsTheyAreWrittenAndErrorsAreKept() async throws {
        let seen = Recorded<String>()
        let result = try await SpawnedPrograms().run(
            shell("echo one; echo two >&2; printf 'three\\r\\nfour'; exit 3")
        ) { seen.add($0) }
        #expect(seen.all == ["one", "three", "four"])
        #expect(result.output == ["one", "three", "four"] && result.errors == ["two"])
        #expect(result.end == .exited(3))
    }

    @Test func theEnvironmentIsOnlyWhatTheRunGives() async throws {
        let result = try await SpawnedPrograms().run(
            shell("/usr/bin/env", environment: ["PATH": "/usr/bin:/bin", "HOME": "/tmp/h"])
        ) { _ in }
        let names = Set(result.output.compactMap { $0.split(separator: "=").first.map(String.init) })
        #expect(names.isSubset(of: ["PATH", "HOME", "PWD", "SHLVL", "_", "OLDPWD"]))
        #expect(result.output.contains("HOME=/tmp/h"))
        #expect(!names.contains("MARFA_API_KEY") && !names.contains("USER"))
    }

    @Test func standardInputIsEmpty() async throws {
        let result = try await SpawnedPrograms().run(shell("cat; echo done")) { _ in }
        #expect(result.output == ["done"] && result.end == .exited(0))
    }

    @Test func aSignalFromElsewhereIsReported() async throws {
        let result = try await SpawnedPrograms().run(shell("kill -9 $$")) { _ in }
        #expect(result.end == .signaled(9))
    }

    @Test func aMissingProgramIsALaunchFailure() async throws {
        let missing = ProgramRun(
            executable: URL(filePath: "/nonexistent/marfa"), arguments: [], environment: [:], timeLimit: .seconds(5))
        await #expect(throws: LaunchFailure.self) { _ = try await SpawnedPrograms().run(missing) { _ in } }
    }

    @Test func aCancelStopsTheProgramAndEveryProcessItStarted() async throws {
        let folder = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: folder) }
        let pids = folder.appending(path: "pids").path
        let started = Recorded<String>()
        let task = Task {
            try await SpawnedPrograms().run(
                shell("sleep 60 & echo $! > '\(pids)'; sleep 60 & echo $! >> '\(pids)'; echo ready; wait")
            ) { started.add($0) }
        }
        while started.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let children = try String(contentsOfFile: pids, encoding: .utf8).split(separator: "\n").compactMap { pid_t($0) }
        #expect(children.count == 2 && children.allSatisfy(alive))
        let clock = ContinuousClock()
        let asked = clock.now
        task.cancel()
        let result = try await task.value
        #expect(result.end == .canceled)
        #expect(clock.now - asked < .seconds(10))
        try await Task.sleep(for: .milliseconds(200))
        #expect(!children.contains(where: alive), "every child of the run is gone")
    }

    @Test func aProgramThatIgnoresTheFirstSignalIsKilledAfterTheGrace() async throws {
        var runner = SpawnedPrograms()
        runner.grace = .milliseconds(300)
        let started = Recorded<String>()
        let task = Task {
            try await runner.run(shell("trap '' TERM; echo ready; while :; do sleep 1; done")) { started.add($0) }
        }
        while started.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        #expect(try await task.value.end == .canceled)
    }

    // The grace is longer than the test may wait, so only the program's own end can be what kills the child.
    @Test(arguments: [ProgramResult.End.canceled, .timedOut])
    func aChildThatIgnoresTheFirstSignalEndsWhenTheProgramDoes(stoppedFor: ProgramResult.End) async throws {
        let folder = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: folder) }
        let child = folder.appending(path: "child").path
        var runner = SpawnedPrograms()
        runner.grace = .seconds(30)
        let script = """
            sh -c 'trap "" TERM; echo $$ > "$0"; while :; do sleep 1; done' '\(child)' &
            while [ ! -s '\(child)' ]; do sleep 0.05; done
            echo $$; wait
            """
        let started = Recorded<String>()
        let limit: Duration = stoppedFor == .timedOut ? .seconds(1) : .seconds(30)
        let task = Task { try await runner.run(shell(script, limit: limit)) { started.add($0) } }
        while started.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        if stoppedFor == .canceled { task.cancel() }
        let clock = ContinuousClock()
        let asked = clock.now
        let result = try await task.value
        #expect(result.end == stoppedFor)
        #expect(clock.now - asked < .seconds(10))
        let leader = try #require(pid_t(started.all[0]))
        let ignoring = try #require(
            pid_t(try String(contentsOfFile: child, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        try await Task.sleep(for: .milliseconds(300))
        let survived = alive(ignoring)
        if survived { kill(ignoring, SIGKILL) }
        #expect(!survived, "the child that ignored SIGTERM is gone")
        #expect(kill(-leader, 0) == -1 && errno == ESRCH, "nothing is left in the run's group")
    }

    @Test func theTimeLimitStopsAProgram() async throws {
        let clock = ContinuousClock()
        let started = clock.now
        let result = try await SpawnedPrograms().run(shell("sleep 30", limit: .milliseconds(300))) { _ in }
        #expect(result.end == .timedOut && clock.now - started < .seconds(10))
    }

    @Test func aProcessLeftHoldingTheOutputDoesNotHoldTheRun() async throws {
        let clock = ContinuousClock()
        let started = clock.now
        let result = try await SpawnedPrograms().run(shell("(sleep 4 &) ; echo done")) { _ in }
        #expect(result.end == .exited(0) && result.output == ["done"])
        #expect(clock.now - started < .seconds(4))
    }

    // Programs that end at once make the exit event race the program becoming waitable.
    @Test func everyRunOfAProgramThatEndsAtOnceEnds() async throws {
        let ended = try await withThrowingTaskGroup(of: ProgramResult.End.self) { group in
            let program = ProgramRun(
                executable: URL(filePath: "/usr/bin/true"), arguments: [], environment: [:], timeLimit: .seconds(30))
            for _ in 0..<500 { group.addTask { try await SpawnedPrograms().run(program) { _ in }.end } }
            return try await group.reduce(into: [ProgramResult.End]()) { $0.append($1) }
        }
        #expect(ended.count == 500 && ended.allSatisfy { $0 == .exited(0) })
    }

    @Test func manyRunsAtOnceKeepTheirOwnOutput() async throws {
        let results = try await withThrowingTaskGroup(of: (Int, ProgramResult).self) { group in
            for index in 0..<12 {
                group.addTask {
                    (index, try await SpawnedPrograms().run(shell("echo \(index); exit \(index)")) { _ in })
                }
            }
            return try await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
        for (index, result) in results {
            #expect(result.output == ["\(index)"] && result.end == .exited(Int32(index)))
        }
    }
}
#endif
