#if DEBUG
import Foundation
import MarfaCore
import MarfaTestSupport
import MarfaTesting
import Testing

@testable import Marfa

extension ACopyDriverHydrating {
    static func flap(_ rig: Rig, drainsEach: Int = 0) async throws {
        let before = rig.drains
        for round in 1...3 {
            await rig.core.change(0, .serverUnreachable(reason: offline, cursor: "1"))
            // The driver's own hearing, since a drop and a return it hears as one are no return to it.
            try await eventually("offline") {
                if case .offline = rig.driver.heard { true } else { false }
            }
            await rig.core.change(0, .serverReachable(cursor: "1"))
            try await eventually("following again") { rig.driver.heard == .following }
            try await eventually("drained") { rig.drains >= before + round * drainsEach }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test func aDriverSendsWhatAnEarlierRunLeftOnceTheCopyFollows() async throws {
        let writes = try await Self.unanswered()
        let core = FakeCore.writer()
        core.state.withLock { $0.queued = writes }
        let rig = Self.rig(core)
        try await eventually("drained") { rig.drains == 1 }
        #expect(rig.clock.waiting == 0, "the drain waited")
        // Still unanswered, so each return of the stream sends it once more, and no more than once.
        try await Self.flap(rig, drainsEach: 1)
        #expect(rig.drains == 4)
        await rig.driver.close()
    }

    @Test func aDriverWithNothingToSendAsksForNoDrain() async throws {
        let rig = Self.rig()
        try await eventually("following") { rig.copy.lifecycle.connection == .following }
        try await Self.flap(rig)
        #expect(rig.drains == 0)
        await rig.driver.close()
    }

    @Test func aWriteTheServerRefusedIsNotDrainedForAsTheStreamComesAndGoes() async throws {
        var writes = try await Self.unanswered()
        for index in writes.indices {
            writes[index].verdict = Marfa.Verdict.refused(Marfa.Refusal(reason: "no", code: "no", message: "no")).core
        }
        let core = FakeCore.writer()
        core.state.withLock { [writes] in $0.queued = writes }
        let rig = Self.rig(core)
        try await eventually("read") { rig.driver.standings.count == 2 }
        try await eventually("following") { rig.driver.heard == .following }
        try await Self.flap(rig)
        #expect(rig.drains == 0)
        await rig.driver.close()
    }

    @Test func aHeldDriverSendsNothingOnceTheCopyFollows() async throws {
        let writes = try await Self.unanswered()
        let pull = DispatchSemaphore(value: 0)
        defer { pull.signal() }
        let core = FakeCore.writer()
        core.state.withLock {
            $0.queued = writes
            $0.catchUpScript = [(pull, nil)]
        }
        let rig = Self.rig(core)
        await rig.driver.hold()
        let updates = Updates(rig.copy.updates())
        pull.signal()
        try await eventually("following") { updates.connection == .following }
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.drains == 0)
        // The witness: the same queue is drained once the hold ends.
        rig.driver.resume()
        try await eventually("drained") { rig.drains >= 1 }
        updates.cancel()
        await rig.driver.close()
    }
}

extension ACopyDriver {
    @Test(arguments: [Marfa.Verdict.blocked(reason: .keySpent), .blocked(reason: .credentialRefused), nil])
    func aNewDriverSendsAndReleasesWhatItFindsWithNoOtherCall(left: Marfa.Verdict?) async throws {
        let fake = WorkingCopy.fake(itemTypes: [Self.noteType])
        fake.verdict = { _ in left }
        _ = try await fake.copy.items.create(Draft(type: "core.note", properties: ["title": "A", "body": "a"]))
        _ = try await fake.copy.queue.drain()
        #expect(try await fake.copy.queue.all().map(\.verdict) == [left])
        fake.verdict = { _ in .accepted }

        let driver = CopyDriver(
            copy: fake.copy, hydrating: CopyHydration(types: ["*"], tier: .all), pace: Self.pace,
            clock: .init(ManualClock()), platform: .silent)
        let updates = Updates(fake.copy.updates())
        try await eventually("the fake copy's first update") { !updates.all.isEmpty }
        fake.sendUpdate(CopyUpdate(reread: .everything, connection: .following))

        try await eventually("sent") { try await fake.copy.queue.all().isEmpty }
        #expect(fake.writes.map(\.verdict) == [.accepted])
        updates.cancel()
        await driver.close()
    }

    // A store with one edit the server answered `401`, though it takes the key for every read.
    struct LeftForASignIn {
        let script = HydrationScript()
        let server: LocalServer
        let store = temporaryStore()

        var sends: Int { server.log.all.count { $0.hasPrefix("PATCH /items/held?") } }

        init() async throws {
            server = try await script.start()
            script.set("/items", [.page(["held"])])
            script.set("/items/held", [.refused])
            let copy = try await open(key: "old")
            _ = try await copy.hydrate(types: ["*"], tier: .library)
            _ = try await copy.items.updateAsRead("held", Edit(properties: ["title": "mine"], baseVersion: 1))
            _ = try await copy.queue.drain()
            guard case .blocked(.credentialRefused, _)? = try await copy.queue.all().first?.verdict else {
                throw Unfinished(what: "the refusal of the edit")
            }
            await copy.close()
        }

        func open(key: String) async throws -> WorkingCopy {
            try await WorkingCopy.open(store: store, server: try Server(url: server.url, key: key))
        }
    }

    static func isRefused(_ driver: CopyDriver) -> Bool {
        if case .keyRefused = driver.heard { true } else { false }
    }

    @Test func anotherKeyGivenToTheCopyAloneSendsWhatTheRefusedOneLeft() async throws {
        let left = try await LeftForASignIn()
        defer { left.server.stop() }
        let copy = try await left.open(key: "old")
        let driver = ADownloadAgain.driver(copy)
        try await eventually("sent once more, and refused") { left.sends == 2 && Self.isRefused(driver) }

        left.script.set("/items/held", [.invalid])
        try await copy.use(try Server(url: left.server.url, key: "new"))

        try await eventually("answered") {
            if case .refused? = try await copy.queue.all().first?.verdict { true } else { false }
        }
        #expect(left.sends == 3)
        await driver.close()
    }

    @Test func aKeyTheServerTakesForReadsAloneSendsAWriteOnceEachTimeTheCopyFollows() async throws {
        let left = try await LeftForASignIn()
        defer { left.server.stop() }
        let copy = try await left.open(key: "old")
        let driver = ADownloadAgain.driver(copy)
        func settles(at sends: Int) async throws {
            try await eventually("\(sends) sends, the last refused") { left.sends >= sends && Self.isRefused(driver) }
            // Time for a loop to show itself.
            try await Task.sleep(for: .milliseconds(200))
            #expect(left.sends == sends && Self.isRefused(driver))
        }
        try await settles(at: 2)

        for _ in 0..<3 { await driver.hear(.reachable) }
        try await settles(at: 2)

        // The app's own call is what finds the copy following again.
        for sends in 3...5 {
            _ = try await copy.catchUp()
            try await settles(at: sends)
        }
        await driver.close()
    }
}
#endif
