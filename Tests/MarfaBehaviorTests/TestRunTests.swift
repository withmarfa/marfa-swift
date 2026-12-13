import Foundation
import MarfaTestSupport
import Testing

struct TestRunTests {
    @Test func aSweepRemovesTheFoldersOfEndedProcessesAndNothingElse() throws {
        let manager = FileManager.default
        let root = TestRun.folder.appending(path: "sweep-\(UUID())", directoryHint: .isDirectory)
        let names = [
            "dead": "4242-\(UUID())", "live": "4343-\(UUID())", "unmarked": "left-by-hand", "old": "old-by-hand",
        ]
        for name in names.values {
            try manager.createDirectory(
                at: root.appending(path: name).appending(path: "inside"), withIntermediateDirectories: true)
        }
        try manager.setAttributes(
            [.modificationDate: Date.now.addingTimeInterval(-2 * 24 * 60 * 60)],
            ofItemAtPath: root.appending(path: "old-by-hand").path(percentEncoded: false))

        TestRun.sweep(root, isAlive: { $0 == 4343 })
        #expect(
            try manager.contentsOfDirectory(atPath: root.path(percentEncoded: false)).sorted()
                == [names["live"]!, names["unmarked"]!].sorted())
        TestRun.sweep(root, isAlive: { _ in false })
        #expect(try manager.contentsOfDirectory(atPath: root.path(percentEncoded: false)) == ["left-by-hand"])
        TestRun.sweep(root.appending(path: "missing"))

        let own = root.appending(path: "\(getpid())-\(UUID())", directoryHint: .isDirectory)
        try manager.createDirectory(at: own, withIntermediateDirectories: true)
        TestRun.sweep(root)
        #expect(manager.fileExists(atPath: own.path(percentEncoded: false)))
    }

    @Test func aProcessIsGoneOnlyWhenTheSystemSaysNoSuchProcess() {
        #expect(TestRun.processIsAlive(getpid()))
        #expect(!TestRun.processIsAlive(pid_t.max))
        // launchd: EPERM for a user, success for root; alive either way.
        #expect(TestRun.processIsAlive(1))
    }
}
