#if DEBUG
import Foundation
import Marfa
import MarfaTestSupport
import MarfaTesting
import Synchronization
import Testing

// Answers when a list next changes as a test says, and logs each ask and each read in order.
final class DateLog: Sendable {
    enum Step: Sendable { case asked, read }

    private struct State {
        var steps: [Step] = []
        var next: Date?
        var failure: (any Error)?
    }

    private let state = Mutex(State())

    init(next: Date?) { state.withLock { $0.next = next } }

    var steps: [Step] { state.withLock { $0.steps } }
    var reads: Int { steps.count { $0 == .read } }

    func answer(_ next: Date?) { state.withLock { $0.next = next } }
    func fail(with error: any Error) { state.withLock { $0.failure = error } }

    func asked() throws -> Date? {
        try state.withLock { state in
            state.steps.append(.asked)
            if let failure = state.failure { throw failure }
            return state.next
        }
    }

    func read() { state.withLock { $0.steps.append(.read) } }

    var reading: Reading<Rows<Item>> {
        let asked: @Sendable (WorkingCopy) async throws -> Date? = { _ in try self.asked() }
        return Reading(placeholder: .unread, changesAt: asked) { copy in
            self.read()
            return try await copy.items.list()
        }
    }

    func reads(of copy: WorkingCopy) -> LiveListReads {
        var reads = LiveListReads(copy: copy)
        let ids = reads.ids
        reads.changesAt = { _ in try self.asked() }
        reads.ids = { filters, sort in
            self.read()
            return try await ids(filters, sort)
        }
        return reads
    }
}

// Serialized, because a posted notification reaches every list open in the process.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct RelativeDates {
    // The two live types behind one face, so that each rule is held to both.
    enum Live: CaseIterable {
        case query
        case list

        @MainActor func open(_ copy: WorkingCopy, _ log: DateLog, _ clock: ManualClock) -> Open {
            switch self {
            case .query: .query(LiveQuery(copy, reading: log.reading, clock: clock))
            case .list: .list(LiveList(copy, reads: log.reads(of: copy), clock: clock))
            }
        }
    }

    @MainActor enum Open {
        case query(LiveQuery<Rows<Item>>)
        case list(LiveList)

        var isLoading: Bool {
            switch self {
            case .query(let query): query.isLoading
            case .list(let list): list.isLoading
            }
        }

        var error: (any Error)? {
            switch self {
            case .query(let query): query.error
            case .list(let list): list.error
            }
        }

        func refresh() async {
            switch self {
            case .query(let query): await query.refresh()
            case .list(let list): await list.refresh()
            }
        }
    }

    static let hour = Duration.seconds(3600)

    static func settled(_ open: Open, _ log: DateLog, reads: Int) async throws {
        try await eventually("read \(reads) ended") { log.reads == reads && !open.isLoading }
    }

    @Test(arguments: CopyKind.allCases, Live.allCases)
    func anOpenListReadsAgainWhenTheDayTurnsAndThenWaitsForTheNext(kind: CopyKind, live: Live) async throws {
        let (copy, clock) = (try await kind.open(), ManualClock())
        let log = DateLog(next: Date.now + 3600)
        let open = live.open(copy, log, clock)
        try await Self.settled(open, log, reads: 1)
        try await eventually("the list waits for the day to turn") { clock.waiting == 1 }
        #expect(clock.requested.allSatisfy { $0 > .seconds(3500) && $0 <= Self.hour })

        clock.advance(by: .seconds(3000))
        #expect(clock.waiting == 1 && log.reads == 1)
        log.answer(Date.now + 86_400)
        clock.advance(by: .seconds(600))
        try await Self.settled(open, log, reads: 2)
        try await eventually("the list waits for the next day") { clock.waiting == 1 }
        #expect(try #require(clock.requested.last) > .seconds(86_000))
        #expect(log.steps == [.asked, .read, .asked, .read])
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases, Live.allCases)
    func theClockAndTheTimeZoneChangingReadAgain(kind: CopyKind, live: Live) async throws {
        let (copy, clock) = (try await kind.open(), ManualClock())
        let log = DateLog(next: Date.now + 3600)
        let open = live.open(copy, log, clock)
        try await Self.settled(open, log, reads: 1)
        for (reads, name) in [(2, Notification.Name.NSSystemClockDidChange), (3, .NSSystemTimeZoneDidChange)] {
            NotificationCenter.default.post(name: name, object: nil)
            try await Self.settled(open, log, reads: reads)
            try await eventually("one wait stands for the old one") { clock.waiting == 1 }
        }

        log.answer(nil)
        await open.refresh()
        #expect(log.reads == 4 && clock.waiting == 0)
        NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil)
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        try await Task.sleep(for: .milliseconds(300))
        #expect(log.reads == 4, "a list with no relative date hears neither")
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases, Live.allCases)
    func anInstantAlreadyPastCostsOneMoreReadAndNoLoop(kind: CopyKind, live: Live) async throws {
        let (copy, clock) = (try await kind.open(), ManualClock())
        let log = DateLog(next: Date.now - 1)
        let open = live.open(copy, log, clock)
        try await Self.settled(open, log, reads: 2)
        try await Task.sleep(for: .milliseconds(300))
        #expect(log.reads == 2 && clock.waiting == 0)

        log.answer(Date.now + 3600)
        await open.refresh()
        #expect(clock.waiting == 1)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases, Live.allCases)
    func aFailedAskNeitherFailsTheReadNorDropsTheWait(kind: CopyKind, live: Live) async throws {
        let (copy, clock) = (try await kind.open(), ManualClock())
        let log = DateLog(next: Date.now + 3600)
        let open = live.open(copy, log, clock)
        try await Self.settled(open, log, reads: 1)
        log.fail(with: MarfaError.store(message: "boom"))
        await open.refresh()
        #expect(log.reads == 2 && open.error == nil && clock.waiting == 1)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aNewReadingAndNewFiltersDropTheWaitOfTheOld(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let (queryClock, listClock) = (ManualClock(), ManualClock())
        let (queryLog, listLog) = (DateLog(next: Date.now + 3600), DateLog(next: Date.now + 3600))
        let query = LiveQuery(copy, reading: queryLog.reading, clock: queryClock)
        let list = LiveList(copy, reads: listLog.reads(of: copy), clock: listClock)
        try await eventually("both wait") { queryClock.waiting == 1 && listClock.waiting == 1 }

        query.reading = .list()
        listLog.answer(nil)
        list.filters = ListFilters(types: ["core.note"])
        #expect(queryClock.waiting == 0 && listClock.waiting == 0)
        try await eventually("both read") { !query.isLoading && !list.isLoading }
        #expect(queryClock.waiting == 0 && listClock.waiting == 0)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aListWithNoFilterSetsNoWait(kind: CopyKind) async throws {
        let (copy, clock) = (try await kind.open(), ManualClock())
        let query = LiveQuery(copy, reading: .list(), clock: clock)
        let list = LiveList(copy, reads: LiveListReads(copy: copy), clock: clock)
        try await eventually("both read") { !query.isLoading && !list.isLoading }
        #expect(clock.requested.isEmpty)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aZoneWithNoIANANameIsRefused(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let offset = try #require(TimeZone(secondsFromGMT: 3600))
        // Foundation takes the abbreviation, and the IANA database holds no zone of that name.
        let abbreviation = try #require(TimeZone(identifier: "PST"))
        for zone in [offset, abbreviation] {
            let reads: [@Sendable () async throws -> Void] = [
                { _ = try await copy.items.list(ListFilters(timeZone: zone)) },
                { _ = try await copy.items.listIDs(ListFilters(timeZone: zone)) },
                { _ = try await copy.search("x", filters: SearchFilters(timeZone: zone)) },
            ]
            for read in reads {
                await #expect { try await read() } throws: { error in
                    if case MarfaError.invalid? = error as? MarfaError { true } else { false }
                }
            }
        }
        #expect(try await copy.items.list(ListFilters(timeZone: TimeZone(identifier: "Asia/Tokyo"))).isEmpty)
        await copy.close()
    }
}

extension FakeViews {
    @Test func theFakeSaysWhenAViewChangesOnlyWhereItHasNoFilter() async throws {
        let copy = Self.fake().copy
        let plain = try await copy.createView(ViewSettings(title: "All"))
        #expect(try await copy.items.viewChangesAt(plain.id) == nil)
        let due = try await copy.createView(
            ViewSettings(title: "Due", query: ViewQuery(filter: "properties.due_at eq today")))
        await #expect(throws: FakeCopyError.unsupported(call: "items.viewChangesAt with a filter")) {
            try await copy.items.viewChangesAt(due.id)
        }
        await #expect(throws: FakeCopyError.unsupported(call: "items.filterChangesAt")) {
            try await copy.items.filterChangesAt("properties.due_at eq today")
        }
        await #expect {
            try await copy.items.viewChangesAt("absent")
        } throws: { error in
            if case .notFound("not_held", _, _)? = error as? MarfaError { true } else { false }
        }
        await copy.close()
    }
}
#endif
