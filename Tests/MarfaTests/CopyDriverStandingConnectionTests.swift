#if DEBUG
import Foundation
import MarfaCore
import MarfaTesting
import Synchronization
import Testing

@testable import Marfa

extension ACopyDriverStanding {
    static let refusedKey = Marfa.MarfaError.unauthorized(code: "unauthorized", message: "no", server: nil)

    // MARK: A refused key

    @Test func aRefusedKeyHoldsWritesTheDriverWouldSendAndNothingElse() {
        let writes = [
            Self.write("open"), Self.write("released", Self.spent()), Self.write("again", Self.spent()),
            Self.write("permission", .blocked(reason: .credentialRefused, refusal: Self.grantRefusal())),
            Self.write("refused", .refused(Self.sentenceOnly())), Self.write("dead", .dead),
            Self.write("failing", .blocked(reason: .failingAlone)), Self.write("behind", dependsOn: ["refused"]),
            Self.write("next", follows: "open"),
        ]
        let standings = WriteStanding.of(writes, released: ["again"], keyRefused: true)
        #expect(standings["open"] == .waitsForSignIn)
        #expect(standings["next"] == .waitsForSignIn)
        #expect(standings["released"] == .waitsForSignIn)
        #expect(standings["again"] == .blocked(.keySpent))
        #expect(standings["permission"] == .needsPermission(Self.grant))
        #expect(standings["refused"] == .refused)
        #expect(standings["dead"] == .dead)
        #expect(standings["failing"] == .blocked(.failingAlone))
        #expect(standings["behind"] == .waitsOn("refused"))
        #expect(WriteStanding.of(writes, released: ["again"], keyRefused: false)["open"] == .willSend)
        #expect(WriteStanding.of(writes, released: ["again"], keyRefused: false)["released"] == .willRelease)
    }

    static func grantRefusal() -> Marfa.Refusal {
        Marfa.Refusal(reason: "credential_refused", code: "forbidden", message: "no", grant: grant)
    }

    @Test func aRefusedKeyMovesTheStandingsOfAFakeCopyWhenTheConnectionDoesAndTellsTheCountStream() async throws {
        let rig = try await ACopyDriver.rig()
        rig.fake.verdict = { _ in nil }
        let told = Mutex(0)
        let listening = Task { for await _ in rig.driver.countChanges() { told.withLock { $0 += 1 } } }
        let first = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        let second = try await rig.driver.updateAsRead(rig.id, rig.edit(["title": "C"]))
        let sending = [first.id: WriteStanding.willSend, second.id: .willSend]
        try await eventually("both writes read as sending") { rig.driver.standings == sending }
        let counts = rig.driver.counts

        // The stream coalesces, so let what the writes told it arrive before counting what the refusal tells.
        try await Task.sleep(for: .milliseconds(100))
        var heard = told.withLock { $0 }
        rig.fake.sendUpdate(CopyUpdate(reread: .parts(Reread.Parts()), connection: .keyRefused(Self.refusedKey)))
        try await eventually("the refusal moved the standings") {
            rig.driver.standings == [first.id: .waitsForSignIn, second.id: .waitsForSignIn]
        }
        try await eventually("the stream told it, though the totals did not move") { told.withLock { $0 } > heard }
        #expect(rig.driver.counts == counts)
        #expect(rig.driver.standings(of: try await rig.stored()) == rig.driver.standings)

        heard = told.withLock { $0 }
        rig.fake.sendUpdate(CopyUpdate(reread: .parts(Reread.Parts()), connection: .following))
        try await eventually("the standings went back") { rig.driver.standings == sending }
        try await eventually("the stream told it") { told.withLock { $0 } > heard }
        // The driver drains as the copy follows again, and the drain marks the second write as waiting.
        try await eventually("drained") { rig.driver.counts == SyncCounts(unsent: 2, waiting: 1) }
        listening.cancel()
    }

    @Test func aWriteMadeWhileTheKeyIsRefusedWaitsForASignInToo() async throws {
        let rig = try await ACopyDriver.rig()
        rig.fake.verdict = { _ in nil }
        rig.fake.sendUpdate(CopyUpdate(reread: .parts(Reread.Parts()), connection: .keyRefused(Self.refusedKey)))
        try await eventually("the driver heard the refusal") { rig.fake.queueReads >= 1 }
        let write = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        #expect(rig.driver.standings[write.id] == .waitsForSignIn)
        #expect(rig.driver.counts == SyncCounts(unsent: 1))
    }

    static func unclaimedWrites() -> [Marfa.QueuedWrite] {
        [
            Self.write("S1", Self.forbidden(), kind: .createItem, body: ["source": "app.x"]),
            Self.write("S2", Self.parked(), kind: .createItem, body: ["source": "app.x"]),
            Self.write("after", follows: "S2"),
        ]
    }

    @Test func aCreateParkedForARefusedKeyWaitsForASignInWhateverEnvelopeItStillCarries() {
        let writes = Self.unclaimedWrites()
        let refused = WriteStanding.of(writes, released: [], keyRefused: true)
        #expect(refused["S1"] == .waitsForSignIn, "a stale forbidden envelope is not the key's source")
        #expect(refused["S2"] == .waitsForSignIn)
        #expect(refused["after"] == .waitsForSignIn)
        #expect(SyncCounts(counting: writes, by: refused) == SyncCounts(unsent: 3, waiting: 0, stuck: 0))

        let accepted = WriteStanding.of(writes, released: [], keyRefused: false)
        #expect(accepted["S1"] == .sourceUnclaimed("app.x"), "witness: the same writes with the key accepted")
        #expect(accepted["S2"] == .sourceUnclaimed("app.x"))
        #expect(accepted["after"] == .waitsOn("S2"))
    }

    @Test func aCreateWhoseOwnRefusalIsA401IsNeverReadAsUnclaimed() {
        let unauthorized = Marfa.Refusal(reason: "credential_refused", code: "unauthorized", message: "no")
        let writes = [
            Self.write("S1", Self.forbidden(), kind: .createItem, body: ["source": "app.x"]),
            Self.write(
                "S2", .blocked(reason: .credentialRefused, refusal: unauthorized), kind: .createItem,
                body: ["source": "app.x"]),
        ]
        let standings = WriteStanding.of(writes, released: [], keyRefused: false)
        #expect(standings["S1"] == .sourceUnclaimed("app.x"))
        #expect(standings["S2"] == .waitsForSignIn)
    }

    @Test func aRefusedKeyMovesAnUnclaimedSourceToASignInOnAFakeCopyAndBackWhenTheKeyIsAccepted() async throws {
        let rig = try await ACopyDriver.rig()
        let stale = Mutex<String?>(nil)
        rig.fake.verdict = { write in
            guard write.kind == .createItem else { return .accepted }
            return stale.withLock { $0 == write.id } ? Self.forbidden() : Self.parked()
        }
        func named(_ title: String) async throws -> Marfa.QueuedWrite {
            try await rig.driver.write {
                var draft = Draft(type: "core.note", properties: ["title": .string(title), "body": "n"])
                draft.source = "app.x"
                return try await $0.items.create(draft)
            }
        }
        let first = try await named("S1")
        stale.withLock { $0 = first.id }
        let second = try await named("S2")
        _ = await rig.driver.sendNow()
        let unclaimed = [first.id: WriteStanding.sourceUnclaimed("app.x"), second.id: .sourceUnclaimed("app.x")]
        #expect(rig.driver.standings == unclaimed)
        #expect(rig.driver.counts == SyncCounts(stuck: 2))

        rig.fake.sendUpdate(CopyUpdate(reread: .parts(Reread.Parts()), connection: .keyRefused(Self.refusedKey)))
        try await eventually("the refused key holds both for a sign-in") {
            rig.driver.standings == [first.id: .waitsForSignIn, second.id: .waitsForSignIn]
        }
        #expect(rig.driver.counts == SyncCounts(unsent: 2))
        #expect(rig.driver.standings(of: try await rig.stored()) == rig.driver.standings)

        rig.fake.sendUpdate(CopyUpdate(reread: .parts(Reread.Parts()), connection: .following))
        try await eventually("the accepted key reads them as unclaimed again") { rig.driver.standings == unclaimed }
        #expect(rig.driver.counts == SyncCounts(stuck: 2))
    }

    @Test(arguments: [
        CopyConnection.connecting, .following, .offline(Marfa.MarfaError.closed(message: "offline")),
        .needsHydration(nil), .stopped(Marfa.MarfaError.closed(message: "stopped")),
    ])
    func aConnectionThatMendsItselfLeavesTheStandingsAlone(connection: CopyConnection) async throws {
        let rig = try await ACopyDriver.rig()
        rig.fake.verdict = { _ in nil }
        let write = try await rig.driver.update(rig.id, rig.edit(["title": "B"]))
        rig.fake.sendUpdate(CopyUpdate(reread: .parts(Reread.Parts(queue: true)), connection: connection))
        let reads = rig.fake.queueReads
        try await eventually("the follow read the queue") { rig.fake.queueReads > reads }
        #expect(rig.driver.standings == [write.id: .willSend])
    }
}

extension ACopyDriverHydrating {
    // Two writes no server has answered, as a drain that lost the server leaves them.
    static func unanswered() async throws -> [MarfaCore.QueuedWrite] {
        let rig = try await ACopyDriver.rig()
        rig.fake.verdict = { _ in nil }
        _ = try await rig.copy.items.update(rig.id, rig.edit(["title": "B"]))
        _ = try await rig.copy.items.updateAsRead(rig.id, rig.edit(["title": "C"]))
        _ = try await rig.copy.queue.drain()
        let writes = try await rig.copy.queue.all()
        #expect(writes.map(\.verdict) == [nil, nil])
        await rig.driver.close()
        return writes.map(\.core)
    }

    @Test func aFollowThatMeetsARefusedKeyHoldsUnansweredWritesUntilTheAppGivesANewKey() async throws {
        let writes = try await Self.unanswered()
        let old = FakeCore.writer()
        old.state.withLock {
            $0.queued = writes
            $0.catchUpFails = .Unauthorized(code: "unauthorized", message: "no", server: nil)
        }
        let new = FakeCore.writer()
        new.state.withLock { $0.queued = writes }
        let rig = Self.rig(old, holder: CoreHolder(old, reopen: { _ in new }))
        let ids = Set(writes.map(\.id))

        try await eventually("held for a sign-in") {
            rig.driver.standings == Dictionary(uniqueKeysWithValues: ids.map { ($0, WriteStanding.waitsForSignIn) })
        }
        #expect(rig.driver.counts.unsent == 2 && rig.driver.counts.stuck == 0)
        #expect(rig.drains == 0, "a driver whose key is refused drained")

        try await rig.driver.use(.stub("new-key"))
        try await eventually("sending again") {
            rig.driver.standings == Dictionary(uniqueKeysWithValues: ids.map { ($0, WriteStanding.willSend) })
        }
        #expect(rig.driver.counts.unsent == 2 && rig.driver.counts.stuck == 0)
        await rig.driver.close()
    }
}
#endif
