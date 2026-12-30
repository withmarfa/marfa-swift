import Foundation
import MarfaTestSupport
import Synchronization
import Testing

@testable import Marfa

@Suite(.timeLimit(.minutes(1)))
struct ADownloadAgain {
    typealias Response = HydrationScript.Response

    struct Whole {
        let script: HydrationScript
        let server: LocalServer
        let copy: WorkingCopy
    }

    // A whole copy of the items `held` and `gone`; the server then lists only `held`, a page before `arrived`.
    static func whole() async throws -> Whole {
        let script = HydrationScript()
        let server = try await script.start()
        let copy = try await WorkingCopy.open(store: temporaryStore(), server: try Server(url: server.url, key: "test"))
        script.set("/items", [.page(["held", "gone"])])
        _ = try await copy.hydrate(types: ["*"], tier: .library)
        script.set("/items", [.page(["held"], next: "next"), .page(["arrived"])])
        return Whole(script: script, server: server, copy: copy)
    }

    static func driver(_ copy: WorkingCopy, clock: ManualClock = ManualClock()) -> CopyDriver {
        CopyDriver(
            copy: copy, hydrating: CopyHydration(types: ["*"], tier: .library), pace: ACopyDriver.pace,
            clock: .init(clock), platform: .silent)
    }

    // Lets the fill read its first page and stops it at the second, until the gate is released.
    static func paused(
        _ whole: Whole, clock: ManualClock = ManualClock(),
        _ work: @escaping @Sendable (CopyDriver) async throws -> Void = { try await $0.downloadAgain() }
    ) async throws -> (HydrationScript.Gate, Task<Void, any Error>, CopyDriver) {
        let gate = HydrationScript.Gate()
        whole.script.set("/items", [.page(["held"], next: "next"), .page(["arrived"]).waiting(on: gate)])
        let driver = driver(whole.copy, clock: clock)
        try await eventually("following") { whole.copy.lifecycle.connection == .following }
        let fill = Task {
            defer { gate.finishEntries() }
            try await work(driver)
        }
        for await _ in gate.entries { break }
        guard gate.entered.withLock({ $0 }) else {
            try await fill.value
            throw Unfinished(what: "the fill ended before its second page was requested")
        }
        return (gate, fill, driver)
    }

    struct Carried: Equatable {
        let id: String
        let kind: WriteKind
        let body: JSONObject
        let baseVersion: Int64?
        let key: String
        let dependsOn: [String]

        init(_ write: QueuedWrite) {
            (id, kind, body, baseVersion) = (write.id, write.kind, write.body, write.baseVersion)
            (key, dependsOn) = (write.idempotencyKey, write.dependsOn)
        }
    }

    @Test func aRefusedWriteAndOnesWaitingForASignInStayAsTheyWereAndTheWaitingOnesAreSentAfter() async throws {
        let whole = try await Self.whole()
        defer { whole.server.stop() }
        let copy = whole.copy
        let held = try #require(try await copy.items.get("held"))
        let refused = try await copy.items.update(
            "held", Edit(properties: ["title": "refused"], baseVersion: held.version))
        let created = try await copy.items.create(Draft(type: "core.note", properties: ["title": "made here"]))
        let made = try #require(created.itemId)
        let edited = try await copy.items.updateAsRead(made, Edit(properties: ["title": "edited here"], baseVersion: 0))
        whole.script.set("/items/held", [.invalid])
        whole.script.set("/items", [.refused])
        _ = try await copy.queue.drain()
        let before = try await copy.queue.all()
        #expect(before.map(\.id) == [refused.id, created.id, edited.id])
        guard case .refused? = before[0].verdict else {
            Issue.record("the first edit was not refused: \(String(describing: before[0].verdict))")
            return
        }
        #expect(before[2].dependsOn == [created.id])
        let standings = WriteStanding.of(before, released: [], releasedFrom: [:], keyRefused: true)
        #expect(standings[created.id] == .waitsForSignIn)

        let (gate, download, driver) = try await Self.paused(whole)
        #expect(try await copy.queue.all() == before, "a download that has begun changed the queue")
        // The server refuses the key again once the download is over, so each write shows what was carried through.
        whole.script.set("/items", [.page(["arrived"]), .refused])
        gate.release()
        try await bounded("the download") { try await download.value }

        #expect(try await copy.items.get("gone") == nil)
        #expect(try await copy.items.get("arrived") != nil)
        #expect(try await copy.items.get("held")?.title == held.title, "a refused edit shows as the server has it")
        #expect(try await copy.items.get(made)?.title == "edited here")
        let after = try await copy.queue.all()
        #expect(after.map(Carried.init) == before.map(Carried.init))
        #expect(after[0] == before[0])
        try await eventually("the create was sent again") {
            whole.server.log.all.count { $0.hasPrefix("POST /items?") || $0.hasPrefix("POST /items ") } >= 2
        }
        await driver.close()
    }

    @MainActor
    @Test func whatIsOnScreenStaysAndComesBackByItselfAndTheProgressIsTold() async throws {
        let whole = try await Self.whole()
        defer { whole.server.stop() }
        let updates = Updates(whole.copy.updates())
        let list = LiveList(whole.copy)
        let query = LiveQuery(whole.copy, reading: .list())
        let edges = LiveQuery(
            whole.copy, reading: Reading(placeholder: -1) { try await $0.edges.from("held").count })
        try await eventually("everything was read") {
            list.count == 2 && list.item(at: 1) != nil && query.value.count == 2 && edges.value == 0
        }

        let (gate, download, driver) = try await Self.paused(whole)
        let incomplete: (any Error) -> Bool = {
            if case .hydrationIncomplete? = $0 as? MarfaError { true } else { false }
        }
        try await eventually("the edges cannot be read") { edges.error.map(incomplete) ?? false }
        #expect(edges.value == 0)
        await #expect(performing: { try await whole.copy.changes(since: nil) }, throws: incomplete)
        try await eventually("read as stale") {
            list.completeness == .stale && query.value.completeness == .stale && !list.isLoading
        }
        #expect(list.count == 2 && query.value.count == 2)
        #expect(list.error == nil && query.error == nil)
        try await eventually("told the progress") {
            updates.all.last?.fill == FillProgress(listed: 1, expected: 2)
        }

        gate.release()
        try await bounded("the download") { try await download.value }
        try await eventually("read again by itself") {
            edges.error == nil && list.completeness == .complete && query.value.completeness == .complete
        }
        #expect(Set(query.value.map(\.id)) == ["held", "arrived"])
        #expect(Set((0..<list.count).compactMap { list.id(at: $0) }) == ["held", "arrived"])
        try await eventually("told the end") { updates.all.last?.fill == nil }
        #expect(!updates.all.contains { if case .needsHydration = $0.connection { true } else { false } })
        await driver.close()
    }

    @Test func aCanceledDownloadKeepsEveryItemStaleAndTheDriverFinishesItInPlace() async throws {
        let whole = try await Self.whole()
        defer { whole.server.stop() }
        let clock = ManualClock()
        let (gate, download, driver) = try await Self.paused(whole, clock: clock)
        download.cancel()
        await #expect {
            try await bounded("the canceled download") { try await download.value }
        } throws: { error in
            if case .canceled? = error as? MarfaError { true } else { false }
        }
        gate.release()
        #expect(try await whole.copy.status().hydration == .stale)
        #expect(try await whole.copy.items.get("gone") != nil)

        whole.script.set("/items", [.page(["arrived"])])
        try await eventually("the driver waits to carry on") { clock.waiting > 0 }
        #expect(try await whole.copy.status().hydration == .stale)
        clock.advance(by: ACopyDriver.pace.firstHydrationWait)
        try await eventually("whole again") { try await whole.copy.status().hydration == .complete }
        #expect(try await whole.copy.items.get("gone") == nil)
        #expect(try await whole.copy.items.get("held") != nil)
        #expect(try await whole.copy.items.get("arrived") != nil)
        let last = try #require(whole.server.log.all.last { $0.hasPrefix("GET /items?") })
        #expect(last.contains("cursor=next"), "read again from the first page")
        await driver.close()
    }

    @Test func aCanceledHydrationThatEmptiedTheCopyIsFinishedByTheDriver() async throws {
        let whole = try await Self.whole()
        defer { whole.server.stop() }
        let clock = ManualClock()
        let (gate, fill, driver) = try await Self.paused(whole, clock: clock) {
            try await $0.hydrate(CopyHydration(types: ["*"], tier: .library))
        }
        fill.cancel()
        await #expect(throws: MarfaError.self) { try await bounded("the canceled fill") { try await fill.value } }
        gate.release()
        #expect(try await whole.copy.status().hydration == .inProgress)
        whole.script.set("/items", [.page(["arrived"])])
        try await eventually("the driver waits to carry on") { clock.waiting > 0 }
        clock.advance(by: ACopyDriver.pace.firstHydrationWait)
        try await eventually("whole again") { try await whole.copy.status().hydration == .complete }
        await driver.close()
    }

    enum Refusal: CaseIterable { case unreachable, key, anotherInstance, reach }

    @Test(arguments: Refusal.allCases)
    func aRefusalBeforeTheFirstPageLeavesAWholeCopyWhole(_ refusal: Refusal) async throws {
        let whole = try await Self.whole()
        defer { whole.server.stop() }
        let write = try await whole.copy.items.updateAsRead(
            "held", Edit(properties: ["title": "mine"], baseVersion: 1))
        switch refusal {
        case .unreachable: whole.script.set("/events", [.unavailable])
        case .key: whole.script.set("/events", [.refused])
        case .anotherInstance:
            whole.script.set("/", [.another])
            whole.script.set("/events", [.stream(cursor: "60", instance: "another")])
        case .reach: whole.script.set("/events", [.reachChanged])
        }
        let requests = whole.server.log.all.count
        await #expect {
            _ = try await whole.copy.downloadAgain()
        } throws: { error in
            guard let error = error as? MarfaError else { return false }
            return switch refusal {
            case .unreachable: error.isTransient
            case .key: error.isKeyRefusal
            case .anotherInstance, .reach: error.isHydrationNeeded
            }
        }
        #expect(!whole.server.log.all.dropFirst(requests).contains { $0.hasPrefix("GET /items?") })
        #expect(try await whole.copy.status().hydration == .complete)
        #expect(try await whole.copy.items.get("gone") != nil)
        #expect(try await whole.copy.queue.all().map(\.id) == [write.id])
        await whole.copy.close()
    }

    @Test func aCopyTheFirstPageEndsReadsExpiredAndTheDriverHydratesIt() async throws {
        let whole = try await Self.whole()
        defer { whole.server.stop() }
        let clock = ManualClock()
        let driver = Self.driver(whole.copy, clock: clock)
        whole.script.set("/items", [.reachChanged, .page(["held", "arrived"])])
        await #expect {
            try await driver.downloadAgain()
        } throws: {
            ($0 as? MarfaError)?.isHydrationNeeded == true
        }
        #expect(try await whole.copy.status().hydration == .expired)
        try await eventually("the driver waits to hydrate") { clock.waiting > 0 }
        clock.advance(by: ACopyDriver.pace.firstHydrationWait)
        try await eventually("whole again") { try await whole.copy.status().hydration == .complete }
        #expect(try await whole.copy.items.get("arrived") != nil)
        await driver.close()
    }

    // A driver whose copy a canceled download left stale, with an edit waiting.
    static func stale(_ whole: Whole, held: Bool) async throws -> CopyDriver {
        let (gate, download, driver) = try await paused(whole)
        _ = try await driver.updateAsRead("held", Edit(properties: ["title": "mine"], baseVersion: 1))
        download.cancel()
        await #expect(throws: Marfa.MarfaError.self) { try await download.value }
        gate.release()
        #expect(try await whole.copy.status().hydration == .stale)
        if held { await driver.hold() }
        return driver
    }

    @Test(arguments: [false, true])
    func aSignOutThatSendsFirstSendsAfterACanceledDownload(held: Bool) async throws {
        let whole = try await Self.whole()
        defer { whole.server.stop() }
        let driver = try await Self.stale(whole, held: held)
        whole.script.set("/items", [.page(["arrived"])])
        try driver.beginSigningOut()
        await driver.drainForSignOut()
        #expect(whole.server.log.all.contains { $0.hasPrefix("PATCH /items/held?") }, "the edit was not sent")
        #expect(try await whole.copy.status().hydration == .complete)
        driver.endSigningOut()
        await driver.close()
    }

    @Test func aSignOutsDownloadRefusesTheAppsOwnWhileHeldAndIsNotRepeatedWhenTheHoldEnds() async throws {
        let whole = try await Self.whole()
        defer { whole.server.stop() }
        let driver = try await Self.stale(whole, held: true)
        let count = { (request: String) in whole.server.log.all.count { $0.hasPrefix(request) } }
        let pages = count("GET /items?tier=")
        let gate = HydrationScript.Gate()
        whole.script.set("/items", [.page(["arrived"]).waiting(on: gate)])
        try driver.beginSigningOut()
        let sending = Task {
            defer { gate.finishEntries() }
            await driver.drainForSignOut()
        }
        for await _ in gate.entries { break }
        try #require(gate.entered.withLock { $0 }, "the sign-out asked for no page")

        await #expect {
            try await driver.downloadAgain()
        } throws: {
            if case .closed? = $0 as? Marfa.MarfaError { true } else { false }
        }
        driver.resume()
        whole.script.set("/items", [.page(["arrived"])])
        gate.release()
        try await bounded("the sending") { await sending.value }

        #expect(try await whole.copy.status().hydration == .complete)
        #expect(count("GET /items?tier=") == pages + 1)
        #expect(count("PATCH /items/held?") == 1)
        driver.endSigningOut()
        await driver.close()
    }

    @Test(arguments: [false, true])
    func aSignOutWhoseDownloadFailsKeepsTheWriteAndAsksAgain(held: Bool) async throws {
        let whole = try await Self.whole()
        let driver = try await Self.stale(whole, held: held)
        let before = try await whole.copy.queue.all()
        whole.server.stop()
        let asked = Mutex<[[QueuedWrite]]>([])
        let result = try await driver.signOut(store: temporaryStore(), using: nil) { question in
            asked.withLock {
                $0.append(question.writes)
                return $0.count == 1 ? .sendFirst : .cancel
            }
        }
        #expect(result == .canceled)
        #expect(asked.withLock { $0 } == [before, before])
        #expect(try await whole.copy.queue.all() == before)
        await driver.close()
    }
}
