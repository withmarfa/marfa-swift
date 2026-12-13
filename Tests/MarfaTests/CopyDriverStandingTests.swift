#if DEBUG
import Foundation
import MarfaTesting
import Synchronization
import Testing

@testable import Marfa

@Suite(.timeLimit(.minutes(1)))
struct ACopyDriverStanding {
    static func spent() -> Verdict {
        .blocked(reason: .keySpent, refusal: Refusal(reason: "spent", code: "spent", message: "spent"))
    }

    static func sentenceOnly() -> Refusal { Refusal(reason: "no", code: "no", message: "no") }

    static let grant = MissingGrant(kind: .type, name: "core.note", level: .write)

    static func write(
        _ id: String, _ verdict: Verdict? = nil, kind: WriteKind = .updateItem, dependsOn: [String] = [],
        follows: String? = nil, waiting: Bool = false, body: JSONObject = [:]
    ) -> QueuedWrite {
        QueuedWrite(
            id: id, kind: kind, idempotencyKey: "key-\(id)", dependsOn: dependsOn, follows: follows,
            verdict: verdict, waiting: waiting, body: body, queuedAt: "2026-12-13T00:00:00Z")
    }

    static func parked() -> Verdict { .blocked(reason: .credentialRefused) }

    static func forbidden() -> Verdict {
        .blocked(
            reason: .credentialRefused,
            refusal: Refusal(reason: "credential_refused", code: "forbidden", message: "no"))
    }

    static func created(_ driver: CopyDriver, _ title: String) async throws -> QueuedWrite {
        try await driver.write {
            try await $0.items.create(Draft(type: "core.note", properties: ["title": .string(title), "body": "n"]))
        }
    }

    // MARK: Behind another write

    @Test(arguments: [BlockedReason.failingAlone, .conflictUnresolved])
    func aWriteBehindABlockedWriteStandsWaitingOnItAndBothAreStuck(reason: BlockedReason) async throws {
        let rig = try await ACopyDriver.rig()
        rig.fake.verdict = { $0.kind == .createItem ? .blocked(reason: reason) : .accepted }
        let create = try await Self.created(rig.driver, "N")
        let edit = try await rig.driver.updateAsRead(
            try #require(create.itemId), Edit(properties: ["title": "M"], baseVersion: 0))
        let counts = await rig.driver.sendNow()

        #expect(rig.driver.standings[create.id] == .blocked(reason))
        #expect(rig.driver.standings[edit.id] == .waitsOn(create.id))
        #expect(counts == SyncCounts(unsent: 0, waiting: 1, stuck: 2))
    }

    @Test func aWriteBehindARefusedWriteStandsWaitingOnItAndIsNotCountedAsOnItsWay() async throws {
        let rig = try await ACopyDriver.rig()
        let create = try await Self.created(rig.driver, "N")
        let edit = try await rig.driver.updateAsRead(
            try #require(create.itemId), Edit(properties: ["title": "M"], baseVersion: 0))
        let queue = try await rig.copy.queue.all()
        var refused = try #require(queue.first { $0.id == create.id })
        refused.verdict = .refused(Self.sentenceOnly())
        let standings = rig.driver.standings(of: queue.map { $0.id == create.id ? refused : $0 })

        #expect(standings[create.id] == .refused)
        #expect(standings[edit.id] == .waitsOn(create.id))
        #expect(standings[edit.id]?.willBeSent == false)
    }

    @Test func aWriteBehindAWriteTheDriverSendsIsWaitingAndWillBeSent() async throws {
        let rig = try await ACopyDriver.rig()
        let create = try await Self.created(rig.driver, "N")
        let edit = try await rig.driver.updateAsRead(
            try #require(create.itemId), Edit(properties: ["title": "M"], baseVersion: 0))
        let held = try await rig.copy.queue.all().map { write in
            var write = write
            write.waiting = write.id == edit.id
            return write
        }
        let standings = rig.driver.standings(of: held)
        #expect(standings[create.id] == .willSend)
        #expect(standings[edit.id] == .willSend)
        #expect(SyncCounts(counting: held, by: standings) == SyncCounts(unsent: 2, waiting: 1, stuck: 0))
    }

    @Test func aWriteWhoseDependencyIsNoLongerQueuedIsSent() {
        let writes = [
            Self.write("late", dependsOn: ["answered"]), Self.write("also", follows: "cleared"),
            Self.write("done", .accepted), Self.write("after", dependsOn: ["done"]),
        ]
        let standings = WriteStanding.of(writes, released: [])
        #expect(standings == ["late": .willSend, "also": .willSend, "after": .willSend])
    }

    @Test func aWriteThatOnlyFollowsARefusedOrDeadWriteIsStillSent() {
        let writes = [
            Self.write("refused", .refused(Self.sentenceOnly())), Self.write("dead", .dead),
            Self.write("afterRefused", follows: "refused"), Self.write("afterDead", follows: "dead"),
            Self.write("onRefused", dependsOn: ["refused"]),
        ]
        let standings = WriteStanding.of(writes, released: [])
        #expect(standings["afterRefused"] == .willSend)
        #expect(standings["afterDead"] == .willSend)
        #expect(standings["onRefused"] == .waitsOn("refused"))
    }

    @Test func aWriteThatFollowsABlockedWriteWaitsOnItAndSoDoesWhatFollowsThat() {
        let writes = [
            Self.write("held", .blocked(reason: .failingAlone)), Self.write("next", follows: "held"),
            Self.write("last", follows: "next"),
        ]
        let standings = WriteStanding.of(writes, released: [])
        #expect(standings["next"] == .waitsOn("held"))
        #expect(standings["last"] == .waitsOn("held"))
    }

    @Test func aChainOfWritesBehindAHeldOneStandsOnTheOneAtItsEndWhateverItsLength() {
        let length = 20_000
        var writes = [Self.write("root", .dead)]
        for index in 0..<length {
            writes.append(Self.write("w\(index)", dependsOn: [index == 0 ? "root" : "w\(index - 1)"]))
        }
        let standings = WriteStanding.of(writes.reversed(), released: [])
        #expect(standings.count == length + 1)
        #expect(standings.values.filter { $0 == .waitsOn("root") }.count == length)
    }

    @Test func aDependencyCycleEndsAndStandsOnTheHeldWriteItIsReachedFrom() {
        let writes = [
            Self.write("root", .refused(Self.sentenceOnly())), Self.write("a", dependsOn: ["root", "b"]),
            Self.write("b", dependsOn: ["a"]), Self.write("c", dependsOn: ["d"]), Self.write("d", dependsOn: ["c"]),
        ]
        let standings = WriteStanding.of(writes, released: [])
        #expect(standings["a"] == .waitsOn("root"))
        #expect(standings["b"] == .waitsOn("root"))
        #expect(standings["c"] == .willSend)
        #expect(standings["d"] == .willSend)
    }

    @Test func aWriteBehindAHeldWriteAndASignInStandsOnTheHeldWrite() {
        let writes = [
            Self.write("signIn", .blocked(reason: .credentialRefused, refusal: Self.sentenceOnly())),
            Self.write("held", .blocked(reason: .instanceChanged)),
            Self.write("both", dependsOn: ["signIn", "held"]), Self.write("only", dependsOn: ["signIn"]),
        ]
        let standings = WriteStanding.of(writes, released: [])
        #expect(standings["both"] == .waitsOn("held"))
        #expect(standings["only"] == .waitsForSignIn)
    }

    // MARK: A spent key

    @Test func aWriteBlockedOnASpentKeyWillBeReleasedUntilTheDriverReleasesItOnce() async throws {
        let rig = try await ACopyDriver.rig()
        let calls = Mutex(0)
        let edit = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        rig.fake.verdict = { write in
            guard write.id == edit.id else { return .accepted }
            calls.withLock { $0 += 1 }
            return Self.spent()
        }
        _ = try await rig.copy.queue.drain()
        _ = try await Self.created(rig.driver, "N")
        #expect(rig.driver.standings[edit.id] == .willRelease)
        #expect(rig.driver.counts == SyncCounts(unsent: 2), "a write the driver releases is not stuck")
        #expect(rig.driver.standings(of: try await rig.copy.queue.all())[edit.id] == .willRelease)

        let counts = await rig.driver.sendNow()
        #expect(calls.withLock { $0 } == 2, "the driver released it once and it was blocked again")
        #expect(rig.driver.standings[edit.id] == .blocked(.keySpent))
        #expect(counts == SyncCounts(stuck: 1))
        #expect(rig.driver.standings(of: try await rig.copy.queue.all())[edit.id] == .blocked(.keySpent))
    }

    @Test func aSecondBlockOnASpentKeyHoldsTheWritesBehindItToo() async throws {
        let rig = try await ACopyDriver.rig()
        let edit = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        rig.fake.verdict = { _ in Self.spent() }
        _ = await rig.driver.sendNow()
        _ = await rig.driver.sendNow()
        let queue = try await rig.copy.queue.all()
        #expect(rig.driver.standings(of: queue)[edit.id] == .blocked(.keySpent))
        let behind = Self.write("behind", dependsOn: [edit.id])
        #expect(rig.driver.standings(of: queue + [behind])["behind"] == .waitsOn(edit.id))
    }

    // MARK: A refused sign-in

    @Test func aWriteBlockedForTheSignInIsWaitingForASignInAndIsNotStuck() async throws {
        let rig = try await ACopyDriver.rig()
        rig.fake.verdict = { $0.kind == .createItem ? .blocked(reason: .credentialRefused) : .accepted }
        let create = try await Self.created(rig.driver, "N")
        let edit = try await rig.driver.updateAsRead(
            try #require(create.itemId), Edit(properties: ["title": "M"], baseVersion: 0))
        let counts = await rig.driver.sendNow()

        #expect(rig.driver.standings[create.id] == .waitsForSignIn)
        #expect(rig.driver.standings[edit.id] == .waitsForSignIn)
        #expect(counts == SyncCounts(unsent: 2, waiting: 1, stuck: 0))
    }

    @Test func aWriteBlockedForAMissingPermissionNeedsItAndIsStuckWithTheWriteBehindIt() async throws {
        let rig = try await ACopyDriver.rig()
        let refusal = Refusal(reason: "forbidden", code: "forbidden", message: "no", grant: Self.grant)
        rig.fake.verdict = {
            $0.kind == .createItem ? .blocked(reason: .credentialRefused, refusal: refusal) : .accepted
        }
        let create = try await Self.created(rig.driver, "N")
        let edit = try await rig.driver.updateAsRead(
            try #require(create.itemId), Edit(properties: ["title": "M"], baseVersion: 0))
        let counts = await rig.driver.sendNow()

        #expect(rig.driver.standings[create.id] == .needsPermission(Self.grant))
        #expect(rig.driver.standings[edit.id] == .waitsOn(create.id))
        #expect(counts == SyncCounts(unsent: 0, waiting: 1, stuck: 2))
    }

    @Test func aParkedWriteThatDependsOnARefusedWriteWaitsOnItAndIsStuck() {
        let writes = [
            Self.write("refused", .refused(Self.sentenceOnly())),
            Self.write("parked", Self.parked(), dependsOn: ["refused"]),
            Self.write("after", follows: "parked"),
        ]
        let standings = WriteStanding.of(writes, released: [])
        #expect(standings["parked"] == .waitsOn("refused"))
        #expect(standings["after"] == .willSend, "the core refuses the parked write, and what only follows it goes")
        #expect(SyncCounts(counting: writes, by: standings) == SyncCounts(unsent: 1, waiting: 1, stuck: 2))
    }

    @Test func aParkedWriteThatFollowsAWriteNeedingAPermissionWaitsOnIt() {
        let refusal = Refusal(reason: "forbidden", code: "forbidden", message: "no", grant: Self.grant)
        let writes = [
            Self.write("needs", .blocked(reason: .credentialRefused, refusal: refusal)),
            Self.write("parked", Self.parked(), follows: "needs"), Self.write("free", Self.parked()),
        ]
        let standings = WriteStanding.of(writes, released: [])
        #expect(standings["parked"] == .waitsOn("needs"))
        #expect(standings["free"] == .waitsForSignIn)
    }

    @Test func aParkedWriteThatOnlyFollowsARefusedWriteStillWaitsForTheSignIn() {
        let writes = [
            Self.write("refused", .refused(Self.sentenceOnly())),
            Self.write("parked", Self.parked(), follows: "refused"),
        ]
        #expect(WriteStanding.of(writes, released: [])["parked"] == .waitsForSignIn)
    }

    @Test func theCoreRefusesWhatDependsOnARefusedWriteAtAnyDepthSoOnlyDependenciesHoldFromIt() {
        let writes = [
            Self.write("R", .refused(Self.sentenceOnly())), Self.write("D", dependsOn: ["R"]),
            Self.write("E", follows: "D"), Self.write("F", dependsOn: ["D"]), Self.write("G", follows: "F"),
        ]
        let standings = WriteStanding.of(writes, released: [])
        #expect(standings["D"] == .waitsOn("R"))
        #expect(standings["F"] == .waitsOn("R"))
        #expect(standings["E"] == .willSend)
        #expect(standings["G"] == .willSend)
    }

    @Test func aHeldWriteHoldsWhatFollowsAtAnyDepthToo() {
        let writes = [
            Self.write("held", .blocked(reason: .failingAlone)), Self.write("D", dependsOn: ["held"]),
            Self.write("E", follows: "D"),
        ]
        #expect(WriteStanding.of(writes, released: [])["E"] == .waitsOn("held"))
    }

    // MARK: A source the key does not claim

    @Test func aCreateRefusedForAnUnclaimedSourceNeedsTheOwnerAndSoDoesEveryCreateNamingIt() {
        let writes = [
            Self.write("refused", Self.forbidden(), kind: .createItem, body: ["source": "app.x"]),
            Self.write("sibling", Self.parked(), kind: .createItem, body: ["source": "app.x"]),
            Self.write("other", Self.parked(), kind: .createItem, body: ["source": "app.y"]),
            Self.write("edit", follows: "sibling"),
        ]
        let standings = WriteStanding.of(writes, released: [])
        #expect(standings["refused"] == .sourceUnclaimed("app.x"))
        #expect(standings["sibling"] == .sourceUnclaimed("app.x"))
        #expect(standings["edit"] == .waitsOn("sibling"))
        #expect(standings["other"] == .waitsForSignIn, "witness: the same block naming another source is a sign-in")
        #expect(SyncCounts(counting: writes, by: standings) == SyncCounts(unsent: 1, waiting: 1, stuck: 3))
    }

    @Test func aForbiddenBlockOnAnythingButACreateNamingASourceIsASignInBlock() {
        let writes = [
            Self.write("edit", Self.forbidden(), body: ["source": "app.x"]),
            Self.write("create", Self.forbidden(), kind: .createItem),
        ]
        let standings = WriteStanding.of(writes, released: [])
        #expect(standings["edit"] == .waitsForSignIn)
        #expect(standings["create"] == .waitsForSignIn)
    }

    @Test(arguments: [
        (Verdict.refused(Refusal(reason: "no")), WriteStanding.refused), (.dead, .dead),
        (.blocked(reason: .recordUnread), .blocked(.recordUnread)),
    ])
    func eachVerdictThatHoldsAWriteBackIsItsOwnStandingAndStuck(verdict: Verdict, standing: WriteStanding) async throws
    {
        let rig = try await ACopyDriver.rig()
        rig.fake.verdict = { _ in verdict }
        let edit = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let counts = await rig.driver.sendNow()
        #expect(rig.driver.standings == [edit.id: standing])
        #expect(counts == SyncCounts(stuck: 1))
    }

    // MARK: Reading

    @Test func theStandingsAndTheCountsAreOneReadAndAnAnsweredWriteHasNone() async throws {
        let rig = try await ACopyDriver.rig(answeredWrites: .clearedByApp)
        rig.fake.verdict = { $0.kind == .createItem ? .accepted : .refused(Self.sentenceOnly()) }
        let create = try await Self.created(rig.driver, "N")
        let edit = try await rig.driver.updateAsRead(
            try #require(create.itemId), Edit(properties: ["title": "M"], baseVersion: 0))
        let counts = await rig.driver.sendNow()

        #expect(try await rig.copy.queue.all().contains { $0.id == create.id }, "the answered write is still queued")
        #expect(rig.driver.standings == [edit.id: .refused])
        #expect(counts == SyncCounts(stuck: 1))
    }

    @Test func aReadWhileADrainRunsAnswersTheLastReadWithoutMixingTwoMoments() async throws {
        let mid = Mutex<[(SyncCounts, [String: WriteStanding])]>([])
        let driverBox = Mutex<CopyDriver?>(nil)
        let rig = try await ACopyDriver.rig(afterDrain: { _ in
            guard let driver = driverBox.withLock({ $0 }) else { return }
            mid.withLock { $0.append((driver.counts, driver.standings)) }
        })
        driverBox.withLock { $0 = rig.driver }
        rig.fake.verdict = { _ in .refused(Self.sentenceOnly()) }
        _ = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let after = await rig.driver.sendNow()

        let read = try #require(mid.withLock { $0.first })
        #expect(read.0 == SyncCounts(unsent: 1), "the drain's answers were not shown while it ran")
        #expect(read.1.values.allSatisfy { $0.willBeSent })
        #expect(after == SyncCounts(stuck: 1))
        #expect(rig.driver.standings.values.allSatisfy { !$0.willBeSent })
    }

    @Test func aClosedDriverAnswersFromItsLastReadAndStandingsOfWritesNeedsNoCopy() async throws {
        let rig = try await ACopyDriver.rig()
        rig.fake.verdict = { _ in .dead }
        let edit = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        _ = await rig.driver.sendNow()
        await rig.driver.close()

        #expect(rig.driver.standings == [edit.id: .dead])
        #expect(rig.driver.counts == SyncCounts(stuck: 1))
        #expect(rig.driver.standings(of: [Self.write("x")]) == ["x": .willSend])
    }
}
#endif
