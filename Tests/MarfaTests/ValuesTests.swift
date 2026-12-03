import Foundation
import MarfaCore
import Testing

@testable import Marfa

@Suite(.timeLimit(.minutes(1)))
struct Values {
    @Test func reportsCarryEveryFieldTheCoreDeclares() {
        func fields(_ value: Any) -> Set<String> {
            Set(Mirror(reflecting: value).children.compactMap(\.label))
        }
        #expect(fields(Marfa.DrainReport()) == fields(Marfa.DrainReport().core))
        // `lastSynced` is the core's `syncedAt`, read as a `Date`.
        #expect(
            fields(Marfa.Status()) == fields(Marfa.Status().core).subtracting(["syncedAt"]).union(["lastSynced"]))
    }

    @Test func aStatusCarriesWhenTheCopyLastSyncedBothWays() throws {
        let stamp = "2026-10-31T09:15:02.123Z"
        var core = Marfa.Status().core
        #expect(core.syncedAt == nil)
        #expect(Marfa.Status(core).lastSynced == nil)

        core.syncedAt = stamp
        let status = Marfa.Status(core)
        let synced = try #require(status.lastSynced)
        #expect(abs(synced.timeIntervalSince1970 - 1_793_438_102.123) < 0.000_5)
        #expect(status.core.syncedAt == stamp)
        #expect(Marfa.Status(status.core) == status)

        core.syncedAt = "not a time"
        #expect(Marfa.Status(core).lastSynced == nil)
        core.syncedAt = "2026-10-31"
        #expect(Marfa.Status(core).lastSynced == nil, "a day alone claimed a sync")
        core.syncedAt = "2026-10-31T09:15:02"
        #expect(Marfa.Status(core).lastSynced == nil, "a time with no zone claimed a sync")
    }

    /// The core's record leaves `read_only` out of an answer that never carried it, as `false`.
    @Test func anItemOfAnAnswerThatNeverCarriedReadOnlyIsNotReadOnly() {
        let older = MarfaCore.Item(
            id: "i", type: "core.note", properties: MarfaCore.JsonObject(members: []), state: .active, tier: nil,
            version: 1, schemaVersion: 1, source: "s", sourceId: nil, occurredAt: "", createdAt: "", updatedAt: "",
            tags: [])
        #expect(!older.readOnly)
        #expect(!Marfa.Item(older).readOnly)

        var newer = older
        newer.readOnly = true
        let item = Marfa.Item(newer)
        #expect(item.readOnly)
        #expect(item.core.readOnly)
        #expect(item.core == newer)
    }

    /// A field the core adds with a default compiles on both sides and would be dropped by the conversion.
    @Test func recordsCarryEveryFieldTheCoreDeclares() {
        func same<T>(_ value: T, _ core: Any) -> Bool {
            let mine = Set(Mirror(reflecting: value).children.compactMap(\.label))
            let theirs = Set(Mirror(reflecting: core).children.compactMap(\.label))
            if mine != theirs { Issue.record("\(T.self): \(mine.symmetricDifference(theirs).sorted())") }
            return mine == theirs
        }
        let item = Marfa.Item(
            id: "i", type: "core.note", properties: [:], state: .active, tier: nil, version: 1, schemaVersion: 1,
            source: "s", sourceId: nil, occurredAt: "", createdAt: "", updatedAt: "", tags: [])
        let edge = Marfa.Edge(
            id: "e", fromId: "a", toId: "b", edgeType: "t", properties: [:], version: 1, createdAt: "",
            updatedAt: "")
        let notHeld = Marfa.NotHeldAttachments(reason: .absent, attachments: 1, bytes: 1, unstated: 0)
        let kept = Marfa.KeptAttachments(
            held: 0, heldBytes: 0, partialBytes: 0, notHeld: 1, notHeldBytes: 1, notHeldByReason: [notHeld])
        let cache = Marfa.FileCache(
            setting: .default, budget: nil, held: nil, heldUnreadable: nil, volumeUnreadable: false,
            backupMarkFailure: nil, attachments: kept)
        let member = Marfa.JSONMember(key: "k", value: .null)
        #expect(same(item, item.core))
        #expect(same(edge, edge.core))
        #expect(same(Marfa.Draft(type: "core.note"), Marfa.Draft(type: "core.note").core))
        #expect(same(Marfa.Edit(baseVersion: 1), Marfa.Edit(baseVersion: 1).core))
        #expect(same(Marfa.ListFilters(), Marfa.ListFilters().core))
        #expect(same(Marfa.SearchFilters(), Marfa.SearchFilters().core))
        let hit = Marfa.SearchHit(item: item, score: 1, snippet: "")
        #expect(same(hit, hit.core))
        let page = Marfa.BinPage(items: [], nextCursor: nil)
        #expect(same(page, page.core))
        let group = Marfa.ViewGroup(key: Marfa.JSONValue.null, count: 0)
        #expect(same(group, group.core))
        #expect(same(cache, cache.core))
        #expect(same(kept, kept.core))
        #expect(same(notHeld, notHeld.core))
        let fetch = Marfa.KeptFetch(fetched: 0, fetchedBytes: 0, attachments: nil)
        #expect(same(fetch, fetch.core))
        #expect(same(member, member.core))
        #expect(same(Marfa.JSONObject(members: [member]), Marfa.JSONObject(members: [member]).core))
    }

    @Test func aFilterCarriesEveryTypeAndStateTheCoreNames() {
        var list = Marfa.ListFilters(types: ["core.note"], states: [.archived])
        #expect(list.types == ["core.note"] && list.states == [.archived])
        list.types = ["core.note", "core.task"]
        list.states = [.active, .archived]
        #expect(Marfa.ListFilters(list.core) == list)
        #expect(
            list.core.types == ["core.note", "core.task"] && list.core.states == [.active, .archived],
            "in a fixed order")
        var search = Marfa.SearchFilters()
        search.types = ["core.note", "core.task"]
        #expect(Marfa.SearchFilters(search.core) == search)
        #expect(Marfa.ListFilters().core.types == nil && Marfa.ListFilters().core.states == nil)
    }

    @Test func jsonRoundTripsThroughItsText() throws {
        let properties: JSONObject = [
            "title": "A note", "count": 3, "ratio": 0.5, "done": false, "none": nil,
            "tags": ["a", "b"], "nested": ["key": "value"],
        ]
        #expect(try JSONObject(json: properties.json()) == properties)
    }

    @Test func anIntegerBeyondWhatADoubleHoldsComesBackExact() throws {
        let read = try JSONObject(json: #"{"id":9007199254740993,"ratio":0.25}"#)
        #expect(read["id"] == .integer(9_007_199_254_740_993))
        #expect(read["ratio"] == .number(0.25))
        #expect(try read.json().contains("9007199254740993"))
    }

    @Test func aNumberReadsAsAnIntegerWhereInt64HoldsItsValue() throws {
        let read = try JSONObject(json: #"{"a":1.0,"b":1e2,"c":9223372036854775808,"d":1.5}"#)
        #expect(read["a"] == .integer(1))
        #expect(read["b"] == .integer(100))
        #expect(read["c"] == .number(9_223_372_036_854_775_808))
        #expect(read["d"] == .number(1.5))
    }

    @Test func aServerNeverShowsItsKey() throws {
        let server = try Server(url: URL(string: "https://marfa.example")!, key: "mk_secret")
        var dumped = ""
        dump(server, to: &dumped)
        let shown = ["\(server)", String(reflecting: server), dumped]
        for text in shown {
            #expect(!text.contains("mk_secret"), "\(text)")
            #expect(text.contains("marfa.example"), "\(text)")
        }
        #expect(Mirror(reflecting: server).children.map(\.label) == ["url"])
    }
}

@Suite(.timeLimit(.minutes(1)))
struct Errors {
    static let cases: [(MarfaCore.MarfaError, Marfa.MarfaError)] = [
        (.NotFound(code: "c", message: "m", server: nil), .notFound(code: "c", message: "m", server: nil)),
        (.Unauthorized(code: "c", message: "m", server: nil), .unauthorized(code: "c", message: "m", server: nil)),
        (.Forbidden(code: "c", message: "m", server: nil), .forbidden(code: "c", message: "m", server: nil)),
        (
            .Validation(code: "c", message: "m", details: nil, server: nil),
            .validation(
                code: "c", message: "m",
                details: nil, server: nil)
        ),
        (
            .Validation(
                code: "edge_constraint_violation", message: "m",
                details: .object(
                    JsonObject(members: [
                        JsonMember(key: "edge_type", value: .string("supersedes")),
                        JsonMember(key: "constraint", value: .string("cardinality")),
                    ])), server: nil),
            .validation(
                code: "edge_constraint_violation", message: "m",
                details: .object(["edge_type": "supersedes", "constraint": "cardinality"]), server: nil)
        ),
        (.UnknownType(message: "m", server: nil), .unknownType(message: "m", server: nil)),
        (
            .RateLimited(code: "c", message: "m", retryAfterSeconds: 9, server: nil),
            .rateLimited(code: "c", message: "m", retryAfterSeconds: 9, server: nil)
        ),
        (
            .Server(status: 503, code: "c", message: "m", details: nil, server: nil),
            .server(
                status: 503, code: "c",
                message: "m", details: nil, server: nil)
        ),
        (
            .Server(status: 409, code: "version_conflict", message: "m", details: nil, server: nil),
            .versionConflict(message: "m", server: nil)
        ),
        (.Network(message: "m"), .network(message: "m")),
        (.Unnamed(status: 429, message: "m", server: nil), .unnamed(status: 429, message: "m", server: nil)),
        (.Decoding(message: "m"), .decoding(message: "m")),
        (.Store(message: "m"), .store(message: "m")),
        (.Io(message: "m"), .io(message: "m")),
        (.StorageFull(message: "m"), .storageFull(message: "m")),
        (
            .SignedOut(origin: "https://marfa.example", message: "m"),
            .signedOut(origin: "https://marfa.example", message: "m")
        ),
        (.NoKeychain(message: "m"), .noKeychain(message: "m")),
        (
            .Redirected(origin: "https://marfa.example", status: 307, location: "/next", message: "m", server: nil),
            .redirected(origin: "https://marfa.example", status: 307, location: "/next", message: "m", server: nil)
        ),
        (
            .Redirected(origin: "https://marfa.example", status: 302, location: nil, message: "m", server: nil),
            .redirected(origin: "https://marfa.example", status: 302, location: nil, message: "m", server: nil)
        ),
        (.NoServer(message: "m"), .noServer(message: "m")),
        (.NoCursor(message: "m"), .noCursor(message: "m")),
        (.HydrationIncomplete(message: "m"), .hydrationIncomplete(message: "m")),
        (.NoCatalog(message: "m"), .noCatalog(message: "m")),
        (
            .WrongSchema(path: "p", reason: "shape", unsent: 2, message: "m"),
            .wrongSchema(path: "p", reason: "shape", unsent: 2, message: "m")
        ),
        (.ReadingHandle(message: "m"), .readingHandle(message: "m")),
        (
            .UnsentDiffers(path: "p", unsent: 2, message: "m"),
            .unsentDiffers(path: "p", unsent: 2, message: "m")
        ),
        (
            .UnsentDiffers(path: "p", unsent: nil, message: "m"),
            .unsentDiffers(path: "p", unsent: nil, message: "m")
        ),
        (
            .CopyExpired(reason: "aged_out", message: "m", server: nil),
            .copyExpired(
                reason: "aged_out", message: "m",
                server: nil)
        ),
        (
            .CopyExpired(reason: "instance_changed", message: "m", server: nil),
            .instanceChanged(
                message: "m",
                server: nil)
        ),
        (
            .StreamIncomplete(reason: "r", message: "m", server: nil),
            .streamIncomplete(
                reason: "r", message: "m",
                server: nil)
        ),
        (.WrongServer(expected: "a", got: "b", message: "m"), .wrongServer(expected: "a", got: "b", message: "m")),
        (.BytesAbsent(hash: "h", reason: "r", message: "m"), .bytesAbsent(hash: "h", reason: "r", message: "m")),
        (
            .NoRoom(hash: "h", size: 5, free: 3, message: "m"),
            .noRoom(hash: "h", size: 5, free: 3, message: "m")
        ),
        (
            .ContractMismatch(served: "3", expected: 2, status: 201, writeSent: true, message: "m", server: nil),
            .contractMismatch(served: "3", expected: 2, status: 201, writeSent: true, message: "m", server: nil)
        ),
        (
            .ContractMismatch(served: nil, expected: 2, status: 200, writeSent: false, message: "m", server: nil),
            .contractMismatch(served: nil, expected: 2, status: 200, writeSent: false, message: "m", server: nil)
        ),
        (
            .ContractMismatch(served: nil, expected: 2, status: nil, writeSent: false, message: "m", server: nil),
            .contractMismatch(served: nil, expected: 2, status: nil, writeSent: false, message: "m", server: nil)
        ),
        (.Canceled(message: "m"), .canceled(message: "m")),
        (.FirstSyncWaiting(message: "m"), .firstSyncWaiting(message: "m")),
        (.SyncPaused(message: "m"), .syncPaused(message: "m")),
        (.Invalid(message: "m"), .invalid(message: "m")),
        (.StoreBusy(message: "m"), .storeBusy(message: "m")),
        (
            .StoreDamaged(path: "p", reason: "malformed", unsent: 3, setAsideStopped: false, message: "m"),
            .storeDamaged(path: "p", reason: "malformed", unsent: 3, setAsideStopped: false, message: "m")
        ),
        (
            .StoreDamaged(path: "p", reason: "malformed", unsent: nil, setAsideStopped: true, message: "m"),
            .storeDamaged(path: "p", reason: "malformed", unsent: nil, setAsideStopped: true, message: "m")
        ),
        (
            .UnsentDiffers(path: "p", unsent: 4, message: "m"),
            .unsentDiffers(path: "p", unsent: 4, message: "m")
        ),
        (
            .ServerTooOld(served: "0.0.77", oldest: "0.0.78", message: "m"),
            .serverTooOld(served: "0.0.77", oldest: "0.0.78", message: "m")
        ),
        (
            .Server(
                status: 409, code: "trash_plan_changed", message: "m",
                details: .object(JsonObject(members: [JsonMember(key: "digest", value: .string("d"))])),
                server: ServerAnswer(
                    status: 409, code: "trash_plan_changed",
                    details: .object(JsonObject(members: [JsonMember(key: "digest", value: .string("d"))])),
                    requestId: nil)),
            .trashPlanChanged(
                message: "m",
                server: Marfa.ServerAnswer(
                    status: 409, code: "trash_plan_changed", details: .object(["digest": "d"]), requestId: nil))
        ),
        (
            .Server(
                status: 500, code: "internal", message: "m", details: nil,
                server: ServerAnswer(status: 500, code: "internal", details: nil, requestId: "req-1")),
            .server(
                status: 500, code: "internal", message: "m", details: nil,
                server: Marfa.ServerAnswer(status: 500, code: "internal", details: nil, requestId: "req-1"))
        ),
        (
            .Validation(
                code: "item_being_removed", message: "m",
                details: .object(JsonObject(members: [JsonMember(key: "id", value: .string("a"))])), server: nil),
            .itemBeingRemoved(id: "a", message: "m")
        ),
        (
            .Validation(code: "item_being_removed", message: "m", details: nil, server: nil),
            .itemBeingRemoved(id: nil, message: "m")
        ),
        (
            .Server(
                status: 413, code: "payload_too_large", message: "m",
                details: .object(JsonObject(members: [JsonMember(key: "limit", value: .string("9"))])),
                server: ServerAnswer(
                    status: 413, code: "payload_too_large",
                    details: .object(JsonObject(members: [JsonMember(key: "limit", value: .string("9"))])),
                    requestId: nil)),
            .server(
                status: 413, code: "payload_too_large", message: "m", details: .object(["limit": "9"]),
                server: Marfa.ServerAnswer(
                    status: 413, code: "payload_too_large", details: .object(["limit": "9"]), requestId: nil))
        ),
    ]

    @Test(arguments: cases)
    func eachCoreErrorArrivesAsItsOwnCase(core: MarfaCore.MarfaError, expected: Marfa.MarfaError) {
        #expect(throws: expected) { try translated { throw core } }
        #expect(expected.code() == core.code())
        #expect(expected.message == "m")
        #expect(expected.localizedDescription == "m")
    }
}

@Suite(.timeLimit(.minutes(1)))
struct Opening {
    @Test func aReadingOpenRefusesAPathWithNoStoreAndMakesNone() async throws {
        let path = temporaryStore()
        await #expect {
            _ = try await WorkingCopy.openReader(store: path)
        } throws: { error in
            if case Marfa.MarfaError.invalid = error { true } else { false }
        }
        #expect(!FileManager.default.fileExists(atPath: path.path))
        let writer = try await WorkingCopy.open(store: path)
        #expect(writer.handle == .writer)
        let reader = try await WorkingCopy.openReader(store: path)
        #expect(reader.handle == .reader)
    }

}

@Suite(.timeLimit(.minutes(1)))
struct OwnValueTypes {
    @Test func everyEnumCaseCrossesToTheGlueAndBack() {
        for kind in Marfa.WriteKind.allCases { #expect(Marfa.WriteKind(kind.core) == kind) }
        for reason in Marfa.BlockedReason.allCases { #expect(Marfa.BlockedReason(reason.core) == reason) }
        for handle in Marfa.Handle.allCases { #expect(Marfa.Handle(handle.core) == handle) }
        for hydration in Marfa.Hydration.allCases { #expect(Marfa.Hydration(hydration.core) == hydration) }
        for field in [Marfa.SortField.createdAt, .updatedAt, .occurredAt, .property(name: "rank")] {
            #expect(Marfa.SortField(field.core) == field)
        }
        for direction in Marfa.SortDirection.allCases { #expect(Marfa.SortDirection(direction.core) == direction) }
        #expect(MarfaCore.EdgeWrittenFrom.allCases.map { Marfa.EdgeWrittenFrom($0) } == Marfa.EdgeWrittenFrom.allCases)
        #expect(Marfa.EdgeWrittenFrom(.none) == .none)
        for kind in Marfa.GrantKind.allCases { #expect(Marfa.GrantKind(kind.core) == kind) }
        for level in Marfa.GrantLevel.allCases { #expect(Marfa.GrantLevel(level.core) == level) }
    }

    @Test func everyVerdictCrossesToTheGlueAndBack() {
        let verdicts: [Marfa.Verdict] =
            [
                .accepted, .merged(fields: ["a"]), .conflicted(siblingId: "s", fields: ["a", "b"]),
                .conflicted(siblingId: nil, fields: [], conflicts: [RowConflict(row: "r1", column: "qty")]),
                .refused(Marfa.Refusal(reason: "r")), .refused(Self.refusal), .dead,
                .blocked(reason: .credentialRefused, refusal: Self.refusal),
            ] + Marfa.BlockedReason.allCases.map { .blocked(reason: $0) }
        for verdict in verdicts { #expect(Marfa.Verdict(verdict.core) == verdict) }
    }

    static let refusal = Marfa.Refusal(
        reason: "validation_error", code: "validation_error", message: "m",
        fields: [Marfa.FieldRefusal(field: "title", message: "too long")], trashed: true,
        grant: Marfa.MissingGrant(kind: .extension, name: "acme", level: .write),
        requestLimit: Marfa.RequestLimit(size: 4, limit: 3))

    @Test func aRefusalArrivesInItsParts() {
        let core = MarfaCore.Refusal(
            reason: "validation_error", code: "validation_error", message: "m",
            fields: [MarfaCore.FieldRefusal(field: "title", message: "too long")], trashed: true,
            grant: MarfaCore.MissingGrant(kind: .extension, name: "acme", level: .write),
            requestLimit: MarfaCore.RequestLimit(size: 4, limit: 3))
        #expect(Marfa.Verdict(.refused(refusal: core)) == .refused(Self.refusal))
    }

    @Test func recordsCrossToTheGlueAndBack() {
        let write = Marfa.QueuedWrite(
            id: "q", kind: .uploadBlob, itemId: "i", toId: "t", edgeId: "e", namespace: "n", tag: "g",
            blob: "b", baseVersion: 2, idempotencyKey: "k", dependsOn: ["d"], follows: "f",
            verdict: .refused(Self.refusal), body: ["title": "kept", "n": 1], answer: ["data": ["id": "i"]],
            refusals: 3, environmentalStreak: 4, lastFailure: Marfa.LastFailure(status: 413, text: "Too Large"),
            seq: 7, queuedAt: "t0", answeredAt: "t1", answeredAfterSeq: 9)
        #expect(Marfa.QueuedWrite(write.core) == write)
        #expect(write.core.environmentalStreak == 4)
        #expect(write.core.lastFailure == MarfaCore.LastFailure(status: 413, text: "Too Large"))
        for failure in [Marfa.LastFailure(status: nil), Marfa.LastFailure(status: 503, text: nil)] {
            #expect(Marfa.LastFailure(failure.core) == failure)
        }
        let waiting = Marfa.QueuedWrite(id: "w", kind: .updateItem, idempotencyKey: "k", waiting: true, queuedAt: "t0")
        #expect(Marfa.QueuedWrite(waiting.core) == waiting)
        let report = Marfa.DrainReport(
            answered: 1, held: 2, undelivered: 3, unsent: 4, unmade: 5, unavailable: "network",
            verdicts: [
                Marfa.DrainVerdict(
                    id: "q", kind: .addTag, itemId: "i", edgeId: "e", verdict: .dead, refusals: 1, replayed: true)
            ],
            stopped: "s", unclaimedSources: ["u"], retryAfterSeconds: 4)
        #expect(Marfa.DrainReport(report.core) == report)
        let hydrated = Marfa.HydrateReport(
            types: ["t"], tier: .feed, edgeTypes: ["e"], items: 1, edges: 2, pages: 3, pagesTotal: 5,
            resumed: true, restarted: "slice_changed", inPlace: true, cursor: "c", registeredTypes: ["app.new"],
            unregisteredTypes: [Marfa.UnregisteredType(id: "app.no", code: "forbidden", message: "m")],
            replacedTypes: ["app.changed"],
            unreplacedTypes: [Marfa.UnregisteredType(id: "app.held", code: "conflict", message: "n")])
        #expect(Marfa.HydrateReport(hydrated.core) == hydrated)
        #expect(Marfa.HydrateReport(hydrated.core).inPlace && hydrated.core.inPlace)
        #expect(
            !Marfa.HydrateReport(types: [], tier: .all, edgeTypes: [], items: 0, edges: 0, pages: 0, cursor: "").inPlace
        )
        let caught = Marfa.CatchUpReport(applied: 1, skipped: 2, cursor: "c", catalogChanged: true, readOnlyHeld: 4)
        #expect(Marfa.CatchUpReport(caught.core) == caught)
        #expect(caught.core.readOnlyHeld == 4)
        #expect(Marfa.CatchUpReport(applied: 0, skipped: 0, cursor: "c").readOnlyHeld == 0)
        let owed = Marfa.CatchUpReport(
            applied: 1, skipped: 0, cursor: "c",
            tables: Marfa.TableFill(
                whole: 1, online: 2, unfilled: 3, pages: 4, rows: 5, failed: 6, failure: "unreachable"))
        #expect(Marfa.CatchUpReport(owed.core) == owed)
        #expect(owed.core.tables.failure == "unreachable" && owed.core.tables.unfilled == 3)
        #expect(Marfa.CatchUpReport(applied: 0, skipped: 0, cursor: "c").tables == Marfa.TableFill())
        let status = Marfa.Status(
            serverOrigin: "o", sliceTypes: ["t"], sliceTier: .library, sliceEdgeTypes: ["e"], pinned: ["p"],
            eventCursor: "c", hydration: .inProgress, items: 1, itemsExpected: 10, itemsListed: 4, edges: 2,
            catalogVersion: 5,
            instanceId: "instance",
            fileCache: FileCache(
                setting: .bytes(bytes: 5), budget: 5, held: 3, heldUnreadable: nil, volumeUnreadable: true,
                backupMarkFailure: "no",
                attachments: KeptAttachments(
                    held: 1, heldBytes: 2, partialBytes: 3, notHeld: 4, notHeldBytes: 5,
                    notHeldByReason: [NotHeldAttachments(reason: .rateLimited, attachments: 4, bytes: 5, unstated: 1)]))
        )
        #expect(Marfa.Status(status.core) == status)
        let unheld = Marfa.Status(hydration: .never)
        #expect(Marfa.Status(unheld.core).catalogVersion == nil)
        let sort = Marfa.Sort(field: .occurredAt, direction: .descending)
        #expect(Marfa.Sort(sort.core) == sort)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct CatalogTypes {
    static func field(_ name: String, declaredBy: String, definition: JSONObject) -> MarfaCore.TypeField {
        MarfaCore.TypeField(
            name: name, fieldType: "string", required: true, label: "Field \(name)", description: "d",
            declaredBy: declaredBy,
            definition: definition.core)
    }

    @Test func anItemTypeArrivesWithEachFieldAndWhereItIsDeclared() {
        let core = MarfaCore.ItemType(
            id: "user.recipe", label: "Recipe", plural: "Recipes to cook", description: "A dish", parent: "user.dish",
            version: 3, revision: nil,
            fields: [
                Self.field(
                    "serves", declaredBy: "user.dish", definition: ["type": "string", "required": true, "x": [1, 2]]),
                Self.field("title", declaredBy: "user.recipe", definition: ["type": "string"]),
            ],
            tables: JsonObject(members: []),
            titleField: "title", bodyField: "method", nameFromBody: false, icon: "lucide:chef-hat",
            linkField: "vendor_id", roles: ["container"], feedDays: 90, origin: .registered, plugin: nil,
            creatable: false)
        let type = Marfa.ItemType(core)
        #expect(
            type
                == Marfa.ItemType(
                    id: "user.recipe", label: "Recipe", plural: "Recipes to cook", description: "A dish",
                    parent: "user.dish", version: 3,
                    fields: [
                        Marfa.TypeField(
                            name: "serves", label: "Field serves", type: "string", required: true, description: "d",
                            declaredBy: "user.dish", definition: ["type": "string", "required": true, "x": [1, 2]]),
                        Marfa.TypeField(
                            name: "title", label: "Field title", type: "string", required: true, description: "d",
                            declaredBy: "user.recipe", definition: ["type": "string"]),
                    ],
                    titleField: "title", bodyField: "method", nameFromBody: false, icon: "lucide:chef-hat",
                    linkField: "vendor_id", roles: ["container"], feedDays: 90, origin: .registered, creatable: false))
        #expect(type.feedDays == 90)
    }

    @Test func anItemTypeWithNoFeedWindowArrivesWithNone() {
        let core = MarfaCore.ItemType(
            id: "user.recipe", label: nil, plural: "Recipes", description: nil, parent: nil, version: 1, revision: nil,
            fields: [], tables: JsonObject(members: []), titleField: nil, bodyField: nil, nameFromBody: true, icon: nil,
            linkField: nil, roles: [], feedDays: nil, origin: .registered, plugin: nil, creatable: true)
        #expect(Marfa.ItemType(core).feedDays == nil)
        #expect(Marfa.ItemType(core).creatable)
    }

    @Test func anEdgeTypeArrivesWithItsReverseNameAndTheEndThatWritesIt() {
        let core = MarfaCore.EdgeType(
            id: "mentor-of", label: "Mentor of", reverseLabel: "Mentored by", description: nil,
            cardinality: "one-to-many",
            reverseName: "mentored-by", writtenFrom: .to, fromTypeConstraints: ["core.person"],
            toTypeConstraints: ["*"], cascadeOnDelete: "block",
            properties: [Self.field("since", declaredBy: "mentor-of", definition: ["type": "string"])],
            shipped: false, acyclic: true, flat: true)
        let type = Marfa.EdgeType(core)
        #expect(
            type
                == Marfa.EdgeType(
                    id: "mentor-of", label: "Mentor of", reverseLabel: "Mentored by", cardinality: "one-to-many",
                    reverseName: "mentored-by",
                    writtenFrom: .to, fromTypeConstraints: ["core.person"], toTypeConstraints: ["*"],
                    cascadeOnDelete: "block",
                    properties: [
                        Marfa.TypeField(
                            name: "since", label: "Field since", type: "string", required: true, description: "d",
                            declaredBy: "mentor-of", definition: ["type": "string"])
                    ],
                    acyclic: true, flat: true))
    }

    @Test func aTypeAndAFieldThatNameNoLabelOrPluralGetTheCoreOnes() {
        #expect(Marfa.ItemType(id: "user.recipe-card").plural == "Recipe Cards")
        let blank = Marfa.ItemType(id: "user.recipe-card", label: "", plural: "")
        #expect(blank.label == nil && blank.plural == "Recipe Cards")
        #expect(Marfa.ItemType(id: "user.recipe-card", label: "Dish", plural: "").plural == "Dishes")
        #expect(Marfa.TypeField(name: "due_at", type: "date", declaredBy: "user.task").label == "Due At")
        #expect(Marfa.ItemType(id: "user.person", label: "Person").plural == "Persons")
        #expect(Marfa.ItemType(id: "user.city", label: "City").plural == "Cities")
        #expect(Marfa.ItemType(id: "user.day", label: "Day").plural == "Days")
        #expect(Marfa.ItemType(id: "user.box", label: "Box").plural == "Boxes")
        #expect(Marfa.ItemType(id: "user.dish", label: "Dish", plural: "Dishes!").plural == "Dishes!")
    }

    @Test func anEdgeTypeWithNoReverseLabelNamesBothEndsByItsLabel() {
        let type = Marfa.EdgeType(id: "related-to", label: "Related to", cardinality: "many-to-many")
        #expect(type.reverseLabel == "Related to")
        let one = Marfa.EdgeType(id: "parent-of", label: "Children", reverseLabel: "Parent", cardinality: "one-to-many")
        #expect(one.reverseLabel == "Parent", "the witness: a registered reverse label stays")
    }

    @Test func aFreshCopyReadsTheBuiltInCatalogWithoutHydration() async throws {
        let copy = try await WorkingCopy.open(store: temporaryStore())
        #expect(try await copy.status().catalogVersion == nil)
        #expect(try await copy.catalog.itemTypes().contains { $0.id == "core.note" })
        #expect(try await copy.catalog.itemType("core.note").id == "core.note")
        #expect(try await copy.catalog.edgeTypes().contains { $0.id == "references" })
        #expect(try await copy.catalog.edgeType("references").id == "references")
        await copy.close()
    }
}
